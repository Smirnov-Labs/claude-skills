#!/usr/bin/env bash
# Sandbox test for wtclean: real git repos and worktrees under a temp dir, with a fake `gh`, a fake `git` that logs
# its calls and a fake Orca CLI on PATH, so it never reaches GitHub or a real Orca and never touches your checkouts.
# The fakes are Python, so they also run under run_bare's PATH, which holds only git, python3 and env.
#   tests/wtclean.sh                  test this checkout's script
#   TOOL=/path/to/wtclean tests/...   test another copy
set -uo pipefail
TOOL=${TOOL:-$(cd "$(dirname "$0")/.." && pwd)/skills/cleaning-merged-worktrees/bin/wtclean}
T=$(mktemp -d /tmp/wtclean-test.XXXXXX) || exit 1
REAL_GIT=$(command -v git)   # recorded before PATH changes: the fake git and the harness both run this one
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
export HOME=$T/home FAKE=$T/fake REAL_GIT ORCA_CLI_COMMAND=$T/bin/orca
unset ORCA_USER_DATA_PATH
pass=0 fail=0 out="" rc=0 M="" W="" H="" WD=$T
check() { if eval "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; echo "     exit $rc, output was: $out"; fi; }

git() { "$REAL_GIT" "$@"; }   # the harness's own git calls skip the logging fake, so git.log shows only wtclean's calls
run() { : > "$FAKE/git.log"; out=$(cd "$WD" && "$TOOL" "$@" 2>&1); rc=$?; }
# like run, but no Orca CLI is reachable: ORCA_CLI_COMMAND is unset and PATH holds only the fakes plus git, python3, env
run_bare() { : > "$FAKE/git.log"; out=$(cd "$WD" && env -u ORCA_CLI_COMMAND PATH="$T/bin:$T/sysbin" "$TOOL" "$@" 2>&1); rc=$?; }
last() { printf '%s\n' "$out" | tail -n 1; }

mkdir -p "$T/bin" "$T/sysbin"
for tool in git python3 env; do ln -s "$(command -v "$tool")" "$T/sysbin/$tool"; done

cat > "$T/bin/git" <<'EOF'
#!/usr/bin/env python3
# Fake git: logs its arguments to $FAKE/git.log, then runs the real git.
# FAKE_GIT_REMOVE_FAIL=1 makes `worktree remove` print "fatal: refused" and exit 128 instead.
# FAKE_GIT_REMOVE_NOOP=1 makes `worktree remove` exit 0 and remove nothing.
# FAKE_GIT_TERM=TEXT: a call whose arguments, joined by spaces, end with TEXT sends SIGTERM to its caller (wtclean) and
# exits 143 without running git, as a time limit that stops the run would.
# FAKE_GIT_VANISH=TEXT: a call whose arguments end with TEXT runs, then deletes $FAKE/vbin/git. When that link is the
# only git on PATH, wtclean's next git call cannot start.
# FAKE_GIT_VERSION=V: `git --version` prints "git version V".
# FAKE_GIT_LIST_FAIL=TEXT: after a call whose arguments end with TEXT, every `worktree list` prints only its first
# record (the main checkout) and exits 128, as git does when it stops at a worktree entry that it cannot read.
# FAKE_GIT_MB_FAIL=1 makes `merge-base --is-ancestor` print "fatal: broken" and exit 128.
import os
import signal
import subprocess
import sys

args = sys.argv[1:]
with open(os.path.join(os.environ["FAKE"], "git.log"), "a") as log:
    log.write(" ".join(args) + "\n")
if args == ["--version"] and os.environ.get("FAKE_GIT_VERSION"):
    print("git version " + os.environ["FAKE_GIT_VERSION"])
    sys.exit(0)
if os.environ.get("FAKE_GIT_TERM") and " ".join(args).endswith(os.environ["FAKE_GIT_TERM"]):
    os.kill(os.getppid(), signal.SIGTERM)
    sys.exit(143)
if os.environ.get("FAKE_GIT_VANISH") and " ".join(args).endswith(os.environ["FAKE_GIT_VANISH"]):
    code = subprocess.run([os.environ["REAL_GIT"]] + args).returncode
    os.unlink(os.path.join(os.environ["FAKE"], "vbin", "git"))
    sys.exit(code)
broken = os.path.join(os.environ["FAKE"], "list.broken")
listing = any(a == "worktree" and b == "list" for a, b in zip(args, args[1:]))
if listing and os.environ.get("FAKE_GIT_LIST_FAIL") and os.path.exists(broken):
    listed = subprocess.run([os.environ["REAL_GIT"]] + args, capture_output=True, text=True).stdout
    print(listed.split("\n\n")[0] + "\n")
    print("fatal: broken worktree entry", file=sys.stderr)
    sys.exit(128)
if os.environ.get("FAKE_GIT_LIST_FAIL") and " ".join(args).endswith(os.environ["FAKE_GIT_LIST_FAIL"]):
    open(broken, "w").close()
if os.environ.get("FAKE_GIT_MB_FAIL") and any(a == "merge-base" and b == "--is-ancestor" for a, b in zip(args, args[1:])):
    print("fatal: broken", file=sys.stderr)
    sys.exit(128)
removing = any(a == "worktree" and b == "remove" for a, b in zip(args, args[1:]))
if removing and os.environ.get("FAKE_GIT_REMOVE_FAIL"):
    print("fatal: refused", file=sys.stderr)
    sys.exit(128)
if removing and os.environ.get("FAKE_GIT_REMOVE_NOOP"):
    sys.exit(0)
os.execv(os.environ["REAL_GIT"], [os.environ["REAL_GIT"]] + args)
EOF

cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env python3
# Fake gh: logs its arguments to $FAKE/gh.log. `pr list -R o/r --head B` prints $FAKE/prs/<B, / as __>.json or [],
# at most --limit entries, as gh does. `api repos/o/r/compare/A...B` is answered from the bare origin ($FAKE_ORIGIN),
# with HTTP 404 when the origin lacks A or B. FAKE_GH_COMPARE=JSON makes compare print JSON instead.
# `api repos/o/r/commits/SHA/pulls?per_page=N` prints $FAKE/commits/SHA.json, at most N entries, or [] when the origin
# has SHA, and GitHub's HTTP 422 answer when it does not.
# FAKE_GH_FAIL=1 plays a 502 and FAKE_GH_GARBAGE=1 an HTML page. Anything else exits 9.
import json
import os
import re
import subprocess
import sys

args = sys.argv[1:]
fake = os.environ["FAKE"]
with open(os.path.join(fake, "gh.log"), "a") as log:
    log.write(" ".join(args) + "\n")
if os.environ.get("FAKE_GH_FAIL"):
    print("HTTP 502", file=sys.stderr)
    sys.exit(1)
if os.environ.get("FAKE_GH_GARBAGE"):
    print("<html>")
    sys.exit(0)


def flag(name):
    return args[args.index(name) + 1] if name in args[:-1] else None


def origin_git(*a):
    cmd = [os.environ["REAL_GIT"], "-C", os.environ["FAKE_ORIGIN"], *a]
    return subprocess.run(cmd, capture_output=True).returncode


if args[:2] == ["pr", "list"] and flag("-R") == "o/r" and flag("--head"):
    prs = os.path.join(fake, "prs", flag("--head").replace("/", "__") + ".json")
    listed = json.load(open(prs)) if os.path.exists(prs) else []
    print(json.dumps(listed[:int(flag("--limit"))] if flag("--limit") else listed))
    sys.exit(0)
if args[:1] == ["api"] and args[1:2] and args[1].startswith("repos/o/r/compare/"):
    base, _, head = args[1][len("repos/o/r/compare/"):].partition("...")
    if os.environ.get("FAKE_GH_COMPARE"):
        print(os.environ["FAKE_GH_COMPARE"])
        sys.exit(0)
    if any(origin_git("cat-file", "-e", c + "^{commit}") != 0 for c in (base, head)):
        print("gh: Not Found (HTTP 404)", file=sys.stderr)
        sys.exit(1)
    if origin_git("merge-base", "--is-ancestor", base, head) == 0:
        print('{"status":"ahead","behind_by":0}')
    else:
        print('{"status":"diverged","behind_by":1}')
    sys.exit(0)
commit = re.fullmatch(r"repos/o/r/commits/([0-9a-f]{40})/pulls\?per_page=(\d+)", args[1]) if len(args) == 2 else None
if args[:1] == ["api"] and commit:
    listed = os.path.join(fake, "commits", commit.group(1) + ".json")
    if os.path.exists(listed):
        print(json.dumps(json.load(open(listed))[:int(commit.group(2))]))
        sys.exit(0)
    if origin_git("cat-file", "-e", commit.group(1) + "^{commit}") == 0:
        print("[]")
        sys.exit(0)
    print('{"message":"No commit found for SHA: %s","status":"422"}' % commit.group(1))
    print("gh: No commit found for SHA: %s (HTTP 422)" % commit.group(1), file=sys.stderr)
    sys.exit(1)
print("fake gh: unexpected: " + " ".join(args), file=sys.stderr)
sys.exit(9)
EOF

cat > "$T/bin/orca" <<'EOF'
#!/usr/bin/env python3
# Fake Orca CLI: logs its arguments to $FAKE/orca.log and answers from files in $FAKE. Any --force, and any command it
# does not know, exits 9. FAKE_ORCA_FAIL=1: every call says Orca is not running. FAKE_ORCA_RM_FAIL=1: `worktree rm`
# refuses. FAKE_ORCA_DELETES_BRANCH=1: `worktree rm` also deletes the worktree's branch. FAKE_PS2_TOUCH=FILE: from its
# second call on, `worktree ps` creates FILE before it answers. FAKE_PS2_PY=CODE: from its second call on, it runs
# the Python statements CODE too, before it answers. They see os, json, subprocess, sys and fake (the $FAKE directory).
# FAKE_ORCA_RM_NOOP=1: `worktree rm` says it removed the worktree and removes nothing. FAKE_ORCA_RM_DIRONLY=1: it
# deletes the directory, leaves git's entry for it, and says it removed the worktree.
import json
import os
import shutil
import subprocess
import sys

args = sys.argv[1:]
fake = os.environ["FAKE"]
with open(os.path.join(fake, "orca.log"), "a") as log:
    log.write(" ".join(args) + "\n")


def reply(obj, code=0):
    print(json.dumps(obj))
    sys.exit(code)


def git(*a):
    return subprocess.run([os.environ["REAL_GIT"], *a], capture_output=True, text=True)


if os.environ.get("FAKE_ORCA_FAIL"):
    reply({"ok": False, "error": {"code": "runtime_unavailable", "message": "Orca is not running"}}, 1)
if "--force" in args:
    sys.exit(9)
if args[:2] == ["repo", "list"]:
    sys.stdout.write(open(os.path.join(fake, "repos.json")).read())
    sys.exit(0)
if args[:2] == ["worktree", "ps"]:
    with open(os.path.join(fake, "ps.count"), "a") as count:
        count.write("x\n")
    if len(open(os.path.join(fake, "ps.count")).read().splitlines()) >= 2 and os.environ.get("FAKE_PS2_TOUCH"):
        open(os.environ["FAKE_PS2_TOUCH"], "a").close()
    if len(open(os.path.join(fake, "ps.count")).read().splitlines()) >= 2 and os.environ.get("FAKE_PS2_PY"):
        exec(os.environ["FAKE_PS2_PY"])
    sys.stdout.write(open(os.path.join(fake, "ps.json")).read())
    sys.exit(0)
if args[:2] == ["worktree", "rm"] and "--worktree" in args[:-1] and args[args.index("--worktree") + 1].startswith("id:R1::"):
    wt = args[args.index("--worktree") + 1][len("id:R1::"):]
    refused = {"ok": False, "error": {"message": "refused"}}
    listing = git("-C", wt, "worktree", "list", "--porcelain").stdout.splitlines()
    if os.environ.get("FAKE_ORCA_RM_FAIL") or not listing:
        reply(refused, 1)
    if os.environ.get("FAKE_ORCA_RM_NOOP"):
        reply({"ok": True, "result": {"removed": True}})
    if os.environ.get("FAKE_ORCA_RM_DIRONLY"):
        shutil.rmtree(wt)
        reply({"ok": True, "result": {"removed": True}})
    main = listing[0][len("worktree "):]
    branch = git("-C", wt, "symbolic-ref", "--quiet", "--short", "HEAD").stdout.strip()
    if git("-C", main, "worktree", "remove", wt).returncode != 0:
        reply(refused, 1)
    if os.environ.get("FAKE_ORCA_DELETES_BRANCH") and branch:
        git("-C", main, "update-ref", "-d", "refs/heads/" + branch)
    reply({"ok": True, "result": {"removed": True}})
print("fake orca: unexpected: " + " ".join(args), file=sys.stderr)
sys.exit(9)
EOF
# A fake lsof, on PATH only for the tests that name $T/lsofbin. It logs its arguments to $FAKE/lsof.log. Without
# LC_ALL=C it exits 3 and prints nothing, so a test that needs its list also proves the tool sets the C locale.
# FAKE_LSOF=fail: it exits 1 and prints nothing. FAKE_LSOF=partial: it prints process 1, then exits 1. FAKE_LSOF=empty:
# it prints nothing and exits 0. Otherwise it prints, in the form of lsof -F, process 1 working in / and process 4242
# ("fake  proc") working in $FAKE_LSOF_CWD, each with the f line that macOS's lsof adds.
mkdir -p "$T/lsofbin"
cat > "$T/lsofbin/lsof" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/lsof.log"
[ "${LC_ALL-}" = C ] || { echo "fake lsof: LC_ALL is not C" >&2; exit 3; }
case "${FAKE_LSOF:-}" in
  fail) exit 1 ;;
  partial) printf 'p1\ncinit\nfcwd\nn/\n'; exit 1 ;;
  empty) exit 0 ;;
esac
printf 'p1\ncinit\nfcwd\nn/\np4242\ncfake  proc\nfcwd\nn%s\n' "${FAKE_LSOF_CWD:-/}"
EOF
chmod +x "$T/bin/git" "$T/bin/gh" "$T/bin/orca" "$T/lsofbin/lsof"
export PATH="$T/bin:$PATH"

# A bare origin (reached as https://github.com/o/r.git through insteadOf) and a main checkout $M on main with one pushed
# commit. The fake Orca lists $M as its only repo and has no worktree rows.
setup() {
  rm -rf "${T:?}/home" "${FAKE:?}" "${T:?}/r"; mkdir -p "$T/home" "$FAKE" "$T/r"
  O=$T/r/origin.git; git init -q --bare -b main "$O"; export FAKE_ORIGIN=$O
  git config --file "$GIT_CONFIG_GLOBAL" url."$O".insteadOf "https://github.com/o/r.git"
  M=$T/r/main; git init -q -b main "$M"; git -C "$M" remote add origin https://github.com/o/r.git
  echo base > "$M/a.txt"; printf '.env\nnode_modules/\n' > "$M/.gitignore"; git -C "$M" add -A
  git -C "$M" commit -qm base; git -C "$M" push -q -u origin main
  printf '{"ok":true,"result":{"repos":[{"id":"R1","path":"%s","kind":"git"}]}}\n' "$M" > "$FAKE/repos.json"
  printf '{"ok":true,"result":{"worktrees":[],"totalCount":0,"truncated":false,"hostScope":{"hostIds":["local"]}}}\n' > "$FAKE/ps.json"
  WD=$M
}
# age PATH: make the worktree's git index and HEAD log look 48 hours old, so the 24-hour check passes
age() {
  local n p
  for n in index logs/HEAD; do
    p=$(git -C "$1" rev-parse --path-format=absolute --git-path "$n")
    if [ -e "$p" ]; then touch -d '48 hours ago' "$p"; fi
  done
}
# mkwt NAME BRANCH: worktree $W=$T/r/NAME of $M on a new BRANCH from origin/main, one pushed commit; H is its HEAD
mkwt() {
  W=$T/r/$1
  git -C "$M" worktree add -q -b "$2" "$W" origin/main
  echo "$2" >> "$W/a.txt"; git -C "$W" commit -qam "work on $2"; git -C "$W" push -q -u origin "$2"
  H=$(git -C "$W" rev-parse HEAD); age "$W"
}
# flutter_files DIR: what flutter pub get and flutter build leave in DIR and DIR/app, ignored as Flutter's .gitignore
# files ignore it, with a local.properties that holds only SDK paths. *.secret is ignored too, for a file to keep.
flutter_files() {
  printf '%s\n' '.dart_tool/' '.flutter-plugins-dependencies' 'GeneratedPluginRegistrant.*' 'Generated.xcconfig' \
    'flutter_export_environment.sh' 'ephemeral/' 'local.properties' '*.secret' >> "$M/.git/info/exclude"
  mkdir -p "$1/.dart_tool" "$1/app/android/app/src/main/java/io/flutter/plugins" "$1/app/ios/Flutter/ephemeral" \
    "$1/app/ios/Runner" "$1/app/linux/flutter/ephemeral"
  echo x > "$1/.dart_tool/package_config.json"; echo x > "$1/app/.flutter-plugins-dependencies"
  echo x > "$1/app/android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java"
  echo x > "$1/app/ios/Runner/GeneratedPluginRegistrant.h"; echo x > "$1/app/ios/Runner/GeneratedPluginRegistrant.m"
  echo x > "$1/app/ios/Flutter/Generated.xcconfig"; echo x > "$1/app/ios/Flutter/flutter_export_environment.sh"
  echo x > "$1/app/ios/Flutter/ephemeral/flutter_lldbinit"; echo x > "$1/app/linux/flutter/ephemeral/.plugin_symlinks"
  printf '%s\n' '## Written by Android Studio and Flutter' 'sdk.dir=/opt/android-sdk' 'flutter.sdk=/opt/flutter' \
    > "$1/app/android/local.properties"
}
# pr BRANCH STATE [HEAD] [CROSS] [COUNT]: add COUNT (default 1) pull requests to what the fake gh lists for BRANCH
# (HEAD defaults to the branch tip)
pr() {
  local head=${3:-}
  [ -n "$head" ] || head=$(git -C "$M" rev-parse "refs/heads/$1")
  mkdir -p "$FAKE/prs"
  python3 - "$FAKE/prs/${1//\//__}.json" "$2" "$head" "${4:-false}" "${5:-1}" <<'PY'
import json
import os
import sys

f, state, head, cross, count = sys.argv[1:6]
prs = json.load(open(f)) if os.path.exists(f) else []
for _ in range(int(count)):
    n = len(prs) + 1
    prs.append({"number": n, "state": state, "headRefOid": head, "isCrossRepository": cross == "true",
                "url": "https://github.com/o/r/pull/%d" % n,
                "mergedAt": "2026-11-%02dT00:00:00Z" % n if state == "MERGED" else None})
with open(f, "w") as out:
    json.dump(prs, out)
PY
}
# cpr SHA NUMBER STATE [HEAD] [FROM] [COUNT]: add COUNT (default 1) pull requests, in the REST API's shape, to what the
# fake gh lists for commit SHA. STATE is open, closed or merged. HEAD defaults to SHA. FROM is o/r (the default), fork
# (head in another repository) or elsewhere (head and base in another repository).
cpr() {
  mkdir -p "$FAKE/commits"
  python3 - "$FAKE/commits/$1.json" "$1" "$2" "$3" "${4:-}" "${5:-o/r}" "${6:-1}" <<'PY'
import json
import os
import sys

f, sha, number, state, head, where, count = sys.argv[1:8]
repos = {"o/r": ("o/r", "o/r"), "fork": ("x/r", "o/r"), "elsewhere": ("x/r", "x/r")}[where]
prs = json.load(open(f)) if os.path.exists(f) else []
for i in range(int(count)):
    prs.append({"number": int(number) + i, "state": "open" if state == "open" else "closed",
                "merged_at": "2026-11-%02dT00:00:00Z" % (int(number) % 28 + 1) if state == "merged" else None,
                "head": {"sha": head or sha, "repo": {"full_name": repos[0]}}, "base": {"repo": {"full_name": repos[1]}}})
with open(f, "w") as out:
    json.dump(prs, out)
PY
}
# orca_repo PATH KIND: add a repository to the fake `repo list` answer
orca_repo() {
  python3 - "$FAKE/repos.json" "$1" "$2" <<'PY'
import json
import sys

f, repo_path, kind = sys.argv[1:4]
d = json.load(open(f))
d["result"]["repos"].append({"id": "R%d" % (len(d["result"]["repos"]) + 1), "path": repo_path, "kind": kind})
with open(f, "w") as out:
    json.dump(d, out)
PY
}
# orca_row PATH [agents=N] [state=S] [live=N] [unverifiable=N] [attached=1] [children=ID,...] [id=ID]:
# add a worktree row to the fake `worktree ps` answer
orca_row() {
  local p=$1; shift
  python3 - "$FAKE/ps.json" "$p" "$@" <<'PY'
import json
import sys

f, row_path = sys.argv[1:3]
kw = dict(a.split("=", 1) for a in sys.argv[3:])
d = json.load(open(f))
d["result"]["worktrees"].append({
    "worktreeId": kw.get("id") or "R1::" + row_path, "path": row_path,
    "agents": [{"state": kw.get("state", "working")} for _ in range(int(kw.get("agents", 0)))],
    "liveTerminalCount": int(kw.get("live", 0)), "unverifiableTerminalCount": int(kw.get("unverifiable", 0)),
    "hasAttachedPty": kw.get("attached") == "1",
    "childWorktreeIds": [c for c in kw.get("children", "").split(",") if c], "isMainWorktree": False})
d["result"]["totalCount"] += 1
with open(f, "w") as out:
    json.dump(d, out)
PY
}
# orca_ps_patch STMT: run the Python statement STMT on the fake `worktree ps` answer, which it sees as d
orca_ps_patch() {
  python3 - "$FAKE/ps.json" "$1" <<'PY'
import json
import sys

f, stmt = sys.argv[1:3]
d = json.load(open(f))
exec(stmt)
with open(f, "w") as out:
    json.dump(d, out)
PY
}
# sleeping PID: wait, for about 2 seconds at most, until the background subshell PID has run its cd and exec'd sleep.
# Before the exec its comm still reads bash, and its working directory may not be set yet. A wait that runs out counts
# as a failed check, so a process test cannot pass without its process.
sleeping() {
  local n
  for n in {1..20}; do
    [ "$(cat "/proc/$1/comm" 2>/dev/null)" = sleep ] && return 0
    sleep 0.1
  done
  fail=$((fail+1)); echo "FAIL process $1 did not exec sleep within 2 seconds"
  return 1
}

# ---- tests ----
setup; run --apply --check
check "--apply with --check is a usage error" '[ $rc -eq 3 ]'
setup; run --bogus
check "an unknown flag is a usage error" '[ $rc -eq 3 ]'
setup; run --repo "$T/nowhere"
check "a --repo that is not a git repository is a usage error" '[ $rc -eq 3 ]'
setup; mkwt wt-a feat/a; pr feat/a MERGED; run
check "a clean, quiet worktree would go" '[ $rc -eq 0 ] && [[ $out == *"would remove  $T/r/wt-a  feat/a"* ]]'
check "the dry run changes nothing" '[ -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/a >/dev/null'
check "the last line counts the run" '[ "$(last)" = "wtclean: 1 to remove, 0 kept (0 merged), 0 errors" ]'
setup; mkwt wt-det feat/det; pr feat/det MERGED; git -C "$W" checkout -q --detach; age "$W"; run
check "a detached worktree with no merged PR on its commit is kept" '[[ $out == *"kept"*"wt-det  (detached): no merged pull request"* ]]'
setup; mkwt wt-lock feat/lock; pr feat/lock MERGED; git -C "$M" worktree lock "$W"; run
check "a locked worktree is kept" '[[ $out == *"wt-lock  feat/lock: locked"* ]]'
setup; mkwt wt-dlock feat/dlock; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; git -C "$M" worktree lock "$W"; age "$W"; run
check "a locked detached worktree is kept" '[[ $out == *"wt-dlock  (detached): locked"* ]] && [ ! -e "$FAKE/gh.log" ]'
setup; mkwt agent-a1b2 feat/agent; pr feat/agent MERGED; run
check "an agent-* directory is kept" '[[ $out == *"agent-a1b2  feat/agent: agent worktree (agent-* or worktree-agent-*)"* ]]'
setup; mkwt wt-ag worktree-agent-a1b2; pr worktree-agent-a1b2 MERGED; run
check "a worktree-agent-* branch is kept" '[[ $out == *"wt-ag  worktree-agent-a1b2: agent worktree"* ]]'
setup; mkwt wt-gone feat/gone; pr feat/gone MERGED; rm -rf "$W"; run
check "a missing directory is kept" '[[ $out == *"wt-gone  feat/gone: directory missing"* ]]'
setup; mkwt wt-broken feat/broken; pr feat/broken MERGED; printf 'gitdir: %s\n' "$T/nowhere" > "$W/.git"; run
check "a worktree git cannot read is kept, not an error" '[ $rc -eq 0 ] && [[ $out == *"wt-broken  feat/broken: git cannot read it"* ]]'
setup; mkwt wt-lab feat/lab; pr feat/lab MERGED; git -C "$M" config remote.origin.url https://gitlab.com/o/r.git; run
check "a repo without a GitHub remote keeps its worktrees" '[ $rc -eq 0 ] && [[ $out == *"(no GitHub remote)"* ]] && [[ $out == *"wt-lab  feat/lab: no GitHub remote"* ]]'
setup; mkwt wt-a feat/a; pr feat/a MERGED; run_bare --repo "$M"
check "without Orca, --repo names the repo" '[[ $out == *"would remove  $T/r/wt-a"* ]] && [ ! -e "$FAKE/orca.log" ]'
setup; mkwt wt-a feat/a; pr feat/a MERGED; run_bare
check "without Orca or --repo, it scans the repo it runs in" '[[ $out == *"would remove  $T/r/wt-a"* ]]'
setup; WD=$T run_bare
check "without Orca or --repo, outside a repo, is a usage error" '[ $rc -eq 3 ]'
setup; mkwt wt-a feat/a; pr feat/a MERGED; ln -s "$M" "$T/r/link"; run_bare --repo "$T/r/link" --repo "$M"
check "a repo named twice, once through a symlink, is scanned once" '[ "$(grep -c "wt-a" <<<"$out")" -eq 1 ]'
setup; mkwt "wt space" feat/space; pr feat/space MERGED; run
check "a path with a space works" '[[ $out == *"would remove  $T/r/wt space  feat/space"* ]]'
setup; orca_repo "$HOME" folder; orca_repo "$T/r/gone" git; run
check "a folder repo and a missing repo are skipped, not errors" '[ $rc -eq 0 ] && [[ $out == *"skip  $T/r/gone: not a git repository"* ]] && [[ $out != *"skip  $HOME"* ]]'
run --check
check "--check prints only its one line when a repo is skipped" '[ $rc -eq 1 ] && [ "$out" = "wtclean: 0 can go, 0 errors" ]'
setup; mkwt wt-a feat/a; mkdir -p "$HOME/.config/orca"; run_bare
check "Orca installed without a CLI on PATH is an error, and bare orca never runs" '[ $rc -eq 2 ] && [[ $out == *"Orca"* ]] && [ ! -e "$FAKE/orca.log" ]'
setup; mkwt wt-a feat/a; ORCA_USER_DATA_PATH=$T/orca-data run_bare
check "ORCA_USER_DATA_PATH without a CLI is an error too" '[ $rc -eq 2 ]'
setup; mkwt wt-v feat/v; pr feat/v MERGED; FAKE_GIT_VERSION=2.31.0 run
check "git 2.31 is new enough" '[ $rc -eq 0 ] && [[ $out == *"would remove  $W  feat/v"* ]]'
FAKE_GIT_VERSION=2.30.9 run --check
check "--check counts an old git as an error" '[ $rc -eq 0 ] && [ "$out" = "wtclean: 0 can go, 1 errors" ]'
FAKE_GIT_VERSION=2.30.9 run --apply
check "git older than 2.31 is an error, and nothing goes" '[ $rc -eq 2 ] && [ -d "$W" ] && [[ $out == *"error         wtclean: wtclean needs git 2.31 or newer"*"2.30.9"* ]]'
setup; FAKE_ORCA_FAIL=1 run --check
check "--check after an Orca failure returns 0, not 2" '[ $rc -eq 0 ] && [[ "$(last)" == *", 1 errors" ]]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; run
check "a merged PR at HEAD: would remove, with its number" '[[ $out == *"would remove  $T/r/wt-m  feat/m  #1"* ]]'
setup; mkwt wt-none feat/none; run
check "no PR keeps it" '[[ $out == *"wt-none  feat/none: no merged pull request"* ]]'
setup; mkwt wt-closed feat/closed; pr feat/closed CLOSED; cpr "$H" 9 merged; run
check "a PR closed without merging keeps it, and its commit is not looked up" '[[ $out == *"wt-closed  feat/closed: no merged pull request"* ]] && ! grep -q "commits/" "$FAKE/gh.log"'
setup; mkwt wt-open feat/open; pr feat/open MERGED; pr feat/open OPEN; run
check "an open PR keeps it even after an earlier merge" '[[ $out == *"wt-open  feat/open: open pull request #2"* ]]'
setup; mkwt wt-many feat/many; pr feat/many MERGED "" false 100; pr feat/many OPEN; run --apply
check "as many PRs as gh lists at once keep it, so an open one past them counts" '[ -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/many >/dev/null && [[ $out == *"wt-many  feat/many: too many pull requests from this branch to check them all"* ]]'
setup; mkwt wt-fork feat/fork; pr feat/fork MERGED "" true; run
check "a merged PR from a fork does not count" '[[ $out == *"wt-fork  feat/fork: no merged pull request"* ]]'
setup; mkwt wt-ahead feat/ahead; pr feat/ahead MERGED; echo x >> "$W/a.txt"; git -C "$W" commit -qam local; age "$W"; run
check "a local commit past the PR head keeps it" '[[ $out == *"wt-ahead  feat/ahead: commits not in the pull request (merged #1)"* ]]'
check "a merged worktree kept for any reason counts as merged" '[ "$(last)" = "wtclean: 0 to remove, 1 kept (1 merged), 0 errors" ]'
setup; mkwt wt-behind feat/behind; OLD=$H; echo y >> "$W/a.txt"; git -C "$W" commit -qam more; git -C "$W" push -q
pr feat/behind MERGED; git -C "$W" reset -q --hard "$OLD"; age "$W"; run
check "HEAD behind a PR head that is present locally would go" '[[ $out == *"would remove  $T/r/wt-behind"* ]]'
setup; mkwt wt-rem feat/rem; git clone -q https://github.com/o/r.git "$T/r/helper"; git -C "$T/r/helper" checkout -q feat/rem
echo z >> "$T/r/helper/a.txt"; git -C "$T/r/helper" commit -qam remote; git -C "$T/r/helper" push -q origin feat/rem
pr feat/rem MERGED "$(git -C "$T/r/helper" rev-parse HEAD)"; run
check "HEAD behind a PR head that is only on GitHub would go, through the compare API" '[[ $out == *"would remove  $T/r/wt-rem"* ]] && grep -q "api repos/o/r/compare/" "$FAKE/gh.log"'
setup; mkwt wt-loc feat/loc; git clone -q https://github.com/o/r.git "$T/r/helper"; git -C "$T/r/helper" checkout -q feat/loc
echo z >> "$T/r/helper/a.txt"; git -C "$T/r/helper" commit -qam remote; git -C "$T/r/helper" push -q origin feat/loc
pr feat/loc MERGED "$(git -C "$T/r/helper" rev-parse HEAD)"; echo l > "$W/b.txt"; git -C "$W" add b.txt; git -C "$W" commit -qm local; age "$W"; run
check "a local-only commit, with a PR head only on GitHub, keeps it" '[[ $out == *"wt-loc  feat/loc: commits not in the pull request"* ]]'
setup; mkwt wt-div feat/div; git clone -q https://github.com/o/r.git "$T/r/helper"; echo d > "$T/r/helper/d.txt"; git -C "$T/r/helper" add d.txt
git -C "$T/r/helper" commit -qm other; git -C "$T/r/helper" push -q origin HEAD:refs/heads/other; pr feat/div MERGED "$(git -C "$T/r/helper" rev-parse HEAD)"; run
check "a compare answer with a missing commit (behind_by 1) keeps it" '[[ $out == *"wt-div  feat/div: commits not in the pull request (merged #1)"* ]] && grep -q "api repos/o/r/compare/" "$FAKE/gh.log"'
setup; mkwt wt-gd feat/gd; pr feat/gd MERGED; echo l > "$W/b.txt"; git -C "$W" add b.txt; git -C "$W" commit -qm local; age "$W"; GIT_DIR=$M/.git run
check "an exported GIT_DIR does not hide a worktree's own commits" '[[ $out == *"wt-gd  feat/gd: commits not in the pull request (merged #1)"* ]]'
setup; mkwt wt-reuse feat/reuse; pr feat/reuse MERGED; pr feat/reuse CLOSED "$(git -C "$M" rev-parse origin/main)"; run
check "a branch reused by a later closed PR still matches its merged PR" '[[ $out == *"would remove  $T/r/wt-reuse  feat/reuse  #1"* ]]'
# A detached worktree, or a branch with no pull request of its own, is matched through the pull requests on its HEAD
# commit. cpr sets what GitHub answers for a commit.
setup; mkwt wt-cd feat/cd; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; age "$W"; run
check "a detached worktree at a merged PR's head would go" '[[ $out == *"would remove  $W  (detached)  #1"* ]] && grep -qxF "api repos/o/r/commits/$H/pulls?per_page=100" "$FAKE/gh.log"'
run --apply
check "apply removes a detached worktree and deletes no branch" '[ $rc -eq 0 ] && [ ! -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/cd >/dev/null && [[ $out == *"removed       $W  (detached)  #1; no branch: HEAD was detached"* ]] && ! grep -q "update-ref" "$FAKE/git.log"'
setup; mkwt wt-src feat/src; git -C "$M" worktree remove "$W"; W=$T/r/wt-ready; git -C "$M" worktree add -q -b ready-1 "$W" "$H"; age "$W"
cpr "$H" 7 merged; run
check "a branch with no PR of its own, at a merged PR's head, would go" '[[ $out == *"would remove  $W  ready-1  #7"* ]] && grep -q "pr list -R o/r --head ready-1" "$FAKE/gh.log" && grep -q "api repos/o/r/commits/$H/pulls" "$FAKE/gh.log"'
run --apply
check "apply deletes a branch with no PR of its own when it is at the PR head" '[ ! -d "$W" ] && ! git -C "$M" rev-parse -q --verify refs/heads/ready-1 >/dev/null && [[ $out == *"removed       $W  ready-1  #7; deleted branch ready-1 (was ${H:0:10})"* ]]'
setup; mkwt wt-src feat/src; OLD=$H; echo y >> "$W/a.txt"; git -C "$W" commit -qam more; git -C "$W" push -q; NEW=$(git -C "$W" rev-parse HEAD)
git -C "$M" worktree remove "$W"; W=$T/r/wt-ready; git -C "$M" worktree add -q -b ready-2 "$W" "$OLD"; age "$W"; cpr "$OLD" 7 merged "$NEW"; run --apply
check "a branch with no PR of its own, behind a merged PR's head, goes and keeps its branch" '[ ! -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/ready-2 >/dev/null && [[ $out == *"removed       $W  ready-2  #7; kept branch ready-2: it is at ${OLD:0:7}, not the PR head ${NEW:0:7}"* ]]'
setup; mkwt wt-cfb feat/cfb; pr feat/cfb MERGED "" true; cpr "$H" 4 merged; run
check "a branch whose only PR is from a fork is matched through its commit" '[[ $out == *"would remove  $W  feat/cfb  #4"* ]]'
setup; mkwt wt-unk feat/unk; echo l >> "$W/a.txt"; git -C "$W" commit -qam local; U=$(git -C "$W" rev-parse HEAD); git -C "$W" checkout -q --detach; age "$W"; run
check "a commit GitHub does not know keeps it, with a reason and no error" '[ $rc -eq 0 ] && [[ $out == *"wt-unk  (detached): GitHub does not know commit ${U:0:7}"* ]] && [ "$(last)" = "wtclean: 0 to remove, 1 kept (0 merged), 0 errors" ]'
setup; mkwt wt-cop feat/cop; cpr "$H" 1 merged; cpr "$H" 2 open; git -C "$W" checkout -q --detach; age "$W"; run
check "an open PR on the commit keeps it" '[[ $out == *"wt-cop  (detached): open pull request #2"* ]]'
setup; mkwt wt-cof feat/cof; cpr "$H" 1 merged; cpr "$H" 2 open "" fork; git -C "$W" checkout -q --detach; age "$W"; run
check "an open fork PR on the commit keeps it too" '[[ $out == *"wt-cof  (detached): open pull request #2"* ]]'
setup; mkwt wt-cfk feat/cfk; cpr "$H" 1 merged "" fork; cpr "$H" 2 merged "" elsewhere; git -C "$W" checkout -q --detach; age "$W"; run
check "a merged PR on the commit from a fork, or into another repository, does not count" '[[ $out == *"wt-cfk  (detached): no merged pull request"* ]]'
setup; mkwt wt-cmany feat/cmany; cpr "$H" 1 merged "" o/r 100; git -C "$W" checkout -q --detach; age "$W"; run
check "as many PRs on a commit as one lookup lists keep it" '[[ $out == *"wt-cmany  (detached): too many pull requests hold this commit to check them all"* ]]'
setup; mkwt wt-cfail feat/cfail; git -C "$W" checkout -q --detach; age "$W"; FAKE_GH_FAIL=1 run
check "a failed commit lookup keeps it with a reason, not an error" '[ $rc -eq 0 ] && [[ $out == *"wt-cfail  (detached): GitHub lookup of commit ${H:0:7} failed: "*"HTTP 502"* ]] && [[ "$(last)" == *", 0 errors" ]]'
FAKE_GH_GARBAGE=1 run
check "a commit lookup that is not JSON keeps it too" '[ $rc -eq 0 ] && [[ $out == *"wt-cfail  (detached): GitHub lookup of commit ${H:0:7} failed: "* ]] && [[ $out != *"Traceback"* ]]'
GONE=0123456789abcdef0123456789abcdef01234567    # a PR head that neither this clone nor the fake GitHub has
setup; mkwt wt-c404 feat/c404; cpr "$H" 5 merged "$GONE"; git -C "$W" checkout -q --detach; age "$W"; run
check "a compare API 404 on the commit path keeps it as a failed lookup" '[ $rc -eq 0 ] && [[ $out == *"wt-c404  (detached): GitHub lookup of commit ${H:0:7} failed: gh api compare"*"HTTP 404"* ]]'
setup; mkwt wt-c404b feat/c404b; cpr "$H" 1 merged; cpr "$H" 5 merged "$GONE"; git -C "$W" checkout -q --detach; age "$W"; run
check "a compare API 404 keeps it even when an older merged PR holds HEAD" '[[ $out == *"wt-c404b  (detached): GitHub lookup of commit ${H:0:7} failed: "* ]] && [[ $out != *"would remove"* ]]'
setup; mkwt wt-cbad feat/cbad; mkdir -p "$FAKE/commits"; printf '[{"number":1,"state":"closed","merged_at":"2026-11-02T00:00:00Z","head":"x","base":{}}]' > "$FAKE/commits/$H.json"
git -C "$W" checkout -q --detach; age "$W"; mkwt wt-cnext feat/cnext; pr feat/cnext MERGED; run
check "a malformed PR record keeps it with a reason, and the scan goes on" '[ $rc -eq 0 ] && [[ $out == *"wt-cbad  (detached): GitHub lookup of commit "*"failed: a pull request record has a head that is not an object"* ]] && [[ $out == *"would remove  $W  feat/cnext  #1"* ]] && [[ "$(last)" == *", 0 errors" ]]'
setup; mkwt wt-cts feat/cts; mkdir -p "$FAKE/commits"
printf '[{"number":2,"state":"closed","merged_at":{},"head":{"sha":"%s"},"base":{}},{"number":1,"state":"closed","merged_at":"2026-11-02T00:00:00Z","head":{"sha":"%s"},"base":{}}]' "$H" "$H" > "$FAKE/commits/$H.json"
git -C "$W" checkout -q --detach; age "$W"; run
check "a PR record whose merged_at is not a time keeps it, with no error" '[ $rc -eq 0 ] && [[ $out == *"wt-cts  (detached): GitHub lookup of commit ${H:0:7} failed: a pull request record has a merged_at that is not a time"* ]] && [[ "$(last)" == *", 0 errors" ]]'
# A PR head that GitHub has and this clone does not: the compare API answers for it.
setup; mkwt wt-cmp feat/cmp; git clone -q https://github.com/o/r.git "$T/r/helper"; git -C "$T/r/helper" checkout -q feat/cmp
echo z >> "$T/r/helper/a.txt"; git -C "$T/r/helper" commit -qam remote; git -C "$T/r/helper" push -q origin feat/cmp; NEW=$(git -C "$T/r/helper" rev-parse HEAD)
cpr "$H" 1 merged; cpr "$H" 5 merged "$NEW"; git -C "$W" checkout -q --detach; age "$W"; FAKE_GH_COMPARE='{"behind_by":false}' run
check "a compare answer whose behind_by is false is not a 0, and keeps it" '[[ $out == *"wt-cmp  (detached): GitHub lookup of commit ${H:0:7} failed: gh api compare "*"gave no behind_by count"* ]] && [[ $out != *"would remove"* ]]'
FAKE_GH_COMPARE='{}' run
check "a compare answer without behind_by keeps it, even when an older merged PR holds HEAD" '[[ $out == *"wt-cmp  (detached): GitHub lookup of commit ${H:0:7} failed: "*"gave no behind_by count"* ]] && [[ $out != *"would remove"* ]]'
setup; mkwt wt-cmq feat/cmq; git clone -q https://github.com/o/r.git "$T/r/helper"; git -C "$T/r/helper" checkout -q feat/cmq
echo z >> "$T/r/helper/a.txt"; git -C "$T/r/helper" commit -qam remote; git -C "$T/r/helper" push -q origin feat/cmq
pr feat/cmq MERGED "$(git -C "$T/r/helper" rev-parse HEAD)"; FAKE_GH_COMPARE='{}' run
check "on the branch path, a compare answer without behind_by is an error" '[ $rc -eq 2 ] && [[ $out == *"gave no behind_by count"* ]]'
setup; mkwt wt-cmb feat/cmb; OLD=$H; echo y >> "$W/a.txt"; git -C "$W" commit -qam more; git -C "$W" push -q; NEW=$(git -C "$W" rev-parse HEAD)
git -C "$W" checkout -q --detach "$OLD"; age "$W"; cpr "$OLD" 1 merged; cpr "$OLD" 5 merged "$NEW"; FAKE_GIT_MB_FAIL=1 run
check "a git merge-base failure keeps it, even when an older merged PR holds HEAD" '[[ $out == *"wt-cmb  (detached): GitHub lookup of commit ${OLD:0:7} failed: git merge-base --is-ancestor"*"failed (exit 128)"* ]] && [[ $out != *"would remove"* ]]'
run
check "without the failure, the newer PR that holds HEAD lets it go" '[[ $out == *"would remove  $W  (detached)  #5"* ]]'
# What only the worktree holds: an unfinished git operation, and commits that only its own logs and refs hold
setup; mkwt wt-bis feat/bis; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; git -C "$W" bisect start >/dev/null; age "$W"; run
check "an unfinished bisect keeps a detached worktree" '[[ $out == *"wt-bis  (detached): unfinished git operation: bisect (merged #1)"* ]]'
setup; mkwt wt-rb feat/rb; pr feat/rb MERGED; mkdir "$(git -C "$W" rev-parse --path-format=absolute --git-path rebase-merge)"; age "$W"; run
check "an unfinished rebase keeps a branch worktree" '[[ $out == *"wt-rb  feat/rb: unfinished git operation: rebase (merged #1)"* ]]'
setup; mkwt wt-bis2 feat/bis2; pr feat/bis2 MERGED; orca_row "$W"
FAKE_PS2_PY="open('$(git -C "$W" rev-parse --path-format=absolute --git-path BISECT_LOG)', 'w').close()" run --apply
check "a bisect that starts after the scan keeps it" '[ -d "$W" ] && [[ $out == *"wt-bis2  feat/bis2: unfinished git operation: bisect (merged #1)"* ]]'
setup; mkwt wt-hl feat/hl; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; echo t >> "$W/a.txt"; git -C "$W" commit -qam detached
git -C "$W" checkout -q --detach "$H"; age "$W"; run --apply
check "a commit made on a detached HEAD, then left, keeps the worktree" '[ -d "$W" ] && [[ $out == *"wt-hl  (detached): its own logs and refs hold 1 commits that no branch, tag or remote branch holds (merged #1)"* ]]'
setup; mkwt wt-src feat/src; git -C "$M" worktree remove "$W"; W=$T/r/wt-ready; git -C "$M" worktree add -q -b ready-3 "$W" "$H"
echo t >> "$W/a.txt"; git -C "$W" commit -qam local; git -C "$W" reset -q --hard "$H"; age "$W"; cpr "$H" 7 merged; run --apply
check "a branch with no PR of its own whose HEAD log holds a dropped commit keeps it, and its branch" '[ -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/ready-3 >/dev/null && [[ $out == *"wt-ready  ready-3: its own logs and refs hold 1 commits that no branch, tag or remote branch holds (merged #7)"* ]]'
setup; mkwt wt-old feat/old; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; echo t >> "$W/a.txt"; git -C "$W" commit -qam detached
git -C "$W" checkout -q --detach "$H"; LOG=$(git -C "$W" rev-parse --path-format=absolute --git-path logs/HEAD)
python3 -c 'import sys; f = sys.argv[1]; kept = open(f).readlines()[-1:]; open(f, "w").writelines(kept)' "$LOG"; age "$W"; run
check "a commit that only the old ID of the last HEAD log entry holds keeps it" '[ "$(wc -l < "$LOG")" -eq 1 ] && [[ $out == *"wt-old  (detached): its own logs and refs hold 1 commits"* ]]'
setup; mkwt wt-orig feat/orig; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; echo t >> "$W/a.txt"; git -C "$W" commit -qam detached
git -C "$W" reset -q --hard "$H"; command rm -f -- "$(git -C "$W" rev-parse --path-format=absolute --git-path logs/HEAD)"; age "$W"; run
check "a commit that only ORIG_HEAD holds keeps it" '[[ $out == *"wt-orig  (detached): its own logs and refs hold 1 commits"* ]]'
setup; mkwt wt-pref feat/pref; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; age "$W"; orca_row "$W"; D=$(git -C "$M" commit-tree -p "$H" -m saved "$H^{tree}")
FAKE_PS2_PY="subprocess.run([os.environ['REAL_GIT'], '-C', '$W', 'update-ref', 'refs/worktree/saved', '$D'])" run --apply
check "a refs/worktree ref made after the scan keeps it" '[ -d "$W" ] && [[ $out == *"wt-pref  (detached): its own logs and refs hold 1 commits that no branch, tag or remote branch holds (merged #1)"* ]] && ! grep -q "worktree rm" "$FAKE/orca.log"'
if "$REAL_GIT" init -q --ref-format=reftable "$T/reftable-probe" 2>/dev/null; then    # git 2.45 or newer
  setup; mkwt wt-src feat/src; R=$T/r/rt; git init -q --ref-format=reftable -b main "$R"; git -C "$R" remote add origin https://github.com/o/r.git
  git -C "$R" fetch -q origin; W=$T/r/wt-rt; git -C "$R" worktree add -q --detach "$W" "$H"; echo t >> "$W/a.txt"; git -C "$W" commit -qam detached
  git -C "$W" checkout -q --detach "$H"; age "$W"; cpr "$H" 1 merged; orca_repo "$R" git; run --apply
  check "a reftable repository keeps a worktree matched through its commit, as its logs cannot be read" '[ -d "$W" ] && [[ $out == *"wt-rt  (detached): its refs are not stored as files, so wtclean cannot read its logs (merged #1)"* ]]'
  command rm -rf -- "$T/reftable-probe"
fi
setup; mkwt wt-c1 feat/c1; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; age "$W"; git -C "$M" worktree add -q --detach "$T/r/wt-c2" "$H"; age "$T/r/wt-c2"; run
check "two worktrees at one commit cost one lookup" '[[ $out == *"would remove  $T/r/wt-c1  (detached)  #1"* ]] && [[ $out == *"would remove  $T/r/wt-c2  (detached)  #1"* ]] && [ "$(grep -c "commits/$H/pulls" "$FAKE/gh.log")" -eq 1 ]'
setup; mkwt wt-sq feat/sq; git -C "$M" worktree remove "$W"; echo s > "$M/s.txt"; git -C "$M" add s.txt; git -C "$M" commit -qm squash; git -C "$M" push -q
S=$(git -C "$M" rev-parse HEAD); W=$T/r/wt-main; git -C "$M" worktree add -q --detach "$W" "$S"; age "$W"; cpr "$S" 1 merged "$H"; run
check "a detached worktree at a squash commit, which is not in the PR's commits, is kept" '[[ $out == *"wt-main  (detached): commits not in the pull request (merged #1)"* ]]'
setup; mkwt agent-c3d4 feat/agc; cpr "$H" 1 merged; git -C "$W" checkout -q --detach; age "$W"; run
check "a detached agent-* worktree is kept" '[[ $out == *"agent-c3d4  (detached): agent worktree"* ]]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; FAKE_GH_FAIL=1 run
check "a gh failure is an error: exit 2" '[ $rc -eq 2 ] && [[ $out == *"error"* ]] && [[ "$(last)" == *", 1 errors" ]]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; FAKE_GH_GARBAGE=1 run
check "gh output that is not JSON is an error, not a traceback" '[ $rc -eq 2 ] && [[ $out != *"Traceback"* ]]'
setup; mkwt wt-u feat/u; pr feat/u MERGED; touch "$W/notes.txt"; age "$W"; run
check "an untracked file keeps it" '[[ $out == *"wt-u  feat/u: local files: 1 untracked files (merged #1)"* ]]'
setup; mkwt wt-t feat/t; pr feat/t MERGED; echo edit >> "$W/a.txt"; age "$W"; run
check "a changed tracked file keeps it" '[[ $out == *"wt-t  feat/t: local files: 1 changed tracked files"* ]]'
setup; mkwt wt-au feat/au; pr feat/au MERGED; git -C "$W" update-index --assume-unchanged a.txt; echo edit >> "$W/a.txt"; age "$W"; run
check "an assume-unchanged edit keeps it" '[[ $out == *"wt-au"*"assume-unchanged or skip-worktree"* ]]'
setup; mkwt wt-sparse feat/sparse; mkdir "$W/docs"; echo d > "$W/docs/d.txt"; git -C "$W" add docs; git -C "$W" commit -qm docs; git -C "$W" push -q
pr feat/sparse MERGED; git -C "$W" sparse-checkout set src; age "$W"; run --apply
check "a sparse-checkout worktree stays, and so does its branch" '[ -d "$W" ] && [ ! -e "$W/docs" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/sparse >/dev/null && [[ $out == *"wt-sparse  feat/sparse: local files: 1 tracked files are marked assume-unchanged or skip-worktree"* ]]'
setup; mkwt wt-env feat/env; pr feat/env MERGED; echo S=1 > "$W/.env"; age "$W"; run
check "an ignored .env keeps it" '[[ $out == *"wt-env  feat/env: local files: ignored files that are not build output: .env"* ]]'
setup; mkwt wt-sp1 feat/sp1; pr feat/sp1 MERGED; printf '[ ]*\n' >> "$M/.git/info/exclude"; echo keep > "$W/   "; age "$W"; run --apply
check "an ignored file named only spaces keeps it, and the file stays" '[ -e "$W/   " ] && [[ $out == *"wt-sp1  feat/sp1: local files: ignored files that are not build output:     (merged #1)"* ]]'
setup; mkwt wt-sp2 feat/sp2; pr feat/sp2 MERGED; echo keep > "$W/   "; age "$W"; run --apply
check "an untracked file named only spaces keeps it, and the file stays" '[ -e "$W/   " ] && [[ $out == *"wt-sp2  feat/sp2: local files: 1 untracked files (merged #1)"* ]] && ! grep -q "worktree remove" "$FAKE/git.log"'
NL=$'\n'; setup; mkwt wt-nl feat/nl; pr feat/nl MERGED; printf 'build*\n' >> "$M/.git/info/exclude"; echo keep > "$W/build$NL"; age "$W"; run --apply
check "an ignored file named build and a newline keeps it, and the file and the branch stay" '[ -e "$W/build$NL" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/nl >/dev/null && [[ $out == *"wt-nl  feat/nl: local files: ignored files that are not build output: build\n (merged #1)"* ]]'
setup; mkwt wt-nm feat/nm; pr feat/nm MERGED; mkdir -p "$W/node_modules/x"; echo 1 > "$W/node_modules/x/i.js"; age "$W"; run
check "build output alone does not keep it" '[[ $out == *"would remove  $T/r/wt-nm"* ]]'
setup; mkwt wt-nx feat/nx; pr feat/nx MERGED; printf '.nx/\n' >> "$M/.git/info/exclude"; mkdir -p "$W/.nx/cache"; echo 1 > "$W/.nx/cache/run.json"; age "$W"; run
check "an Nx cache (.nx) alone does not keep it" '[[ $out == *"would remove  $T/r/wt-nx  feat/nx"* ]]'
setup; mkwt wt-nxrc feat/nxrc; pr feat/nxrc MERGED; printf '.nx*\n' >> "$M/.git/info/exclude"; echo keep > "$W/.nxrc"; age "$W"; run
check "an ignored file whose name only starts with .nx keeps it" '[[ $out == *"wt-nxrc  feat/nxrc: local files: ignored files that are not build output: .nxrc (merged #1)"* ]]'
setup; mkwt wt-fl feat/fl; pr feat/fl MERGED; flutter_files "$W"; age "$W"; run
check "Flutter's generated files and an SDK-only local.properties do not keep it" '[[ $out == *"would remove  $T/r/wt-fl  feat/fl"* ]]'
setup; mkwt wt-flk feat/flk; pr feat/flk MERGED; flutter_files "$W"; echo custom.setting=1 >> "$W/app/android/local.properties"; age "$W"; run
check "a local.properties with any other key keeps it, and the report names only that file" '[[ $out == *"wt-flk  feat/flk: local files: ignored files that are not build output: app/android/local.properties (merged #1)"* ]]'
setup; mkwt wt-flj feat/flj; pr feat/flj MERGED; flutter_files "$W"; echo keep > "$W/app/android/app/src/main/java/notes.secret"; age "$W"; run
check "a folder off the list keeps it when it holds a file that is not build output, and the report names the file" '[[ $out == *"wt-flj  feat/flj: local files: ignored files that are not build output: app/android/app/src/main/java/notes.secret (merged #1)"* ]]'
setup; mkwt wt-fold feat/fold; pr feat/fold MERGED; printf 'private/\n' >> "$M/.git/info/exclude"; mkdir -p "$W/private/keys"; echo k > "$W/private/keys/api.txt"; age "$W"; run
check "an ignored folder that git names alone keeps it, and the report names the file in it" '[[ $out == *"wt-fold  feat/fold: local files: ignored files that are not build output: private/keys/api.txt (merged #1)"* ]]'
# wtclean.disposable: more build output, from the repository's local git config
setup; mkwt wt-dp feat/dp; pr feat/dp MERGED; printf '%s\n' .reports/ schema.json >> "$M/.git/info/exclude"; mkdir "$W/.reports"; echo r > "$W/.reports/r.md"; echo s > "$W/schema.json"; age "$W"; run
check "without wtclean.disposable, ignored files off the list keep it, and no new line prints" '[[ $out == *"wt-dp  feat/dp: local files: ignored files that are not build output: .reports/r.md, schema.json (merged #1)"* ]] && [[ $out != *"build output  "* ]]'
git -C "$M" config --local --add wtclean.disposable .reports/; git -C "$M" config --local --add wtclean.disposable schema.json; run
check "wtclean.disposable paths count as build output, and the report names them under the repo line" '[[ $out == *"repo $M (o/r)${NL}  build output  .reports/, schema.json (wtclean.disposable)${NL}"* ]] && [[ $out == *"would remove  $W  feat/dp  #1"* ]]'
run --check
check "--check still prints only its one line" '[ $rc -eq 0 ] && [ "$out" = "wtclean: 1 can go, 0 errors" ]'
run --apply
check "apply removes it, its disposable files too" '[ ! -d "$W" ] && [[ $out == *"removed       $W  feat/dp  #1"* ]]'
setup; mkwt wt-dr feat/dr; pr feat/dr MERGED; printf '%s\n' gen/ 'schema.json*' >> "$M/.git/info/exclude"; mkdir -p "$W/gen" "$W/pkg/gen"
echo x > "$W/gen/a.go"; echo x > "$W/pkg/gen/b.go"; echo x > "$W/schema.json.bak"; git -C "$M" config --local --add wtclean.disposable gen/
git -C "$M" config --local --add wtclean.disposable schema.json; age "$W"; run
check "a disposable path counts from the worktree root only, and one without / names one file" '[[ $out == *"wt-dr  feat/dr: local files: ignored files that are not build output: "*"schema.json.bak"* ]] && [[ $out == *"wt-dr"*"pkg/gen/b.go"* ]] && [[ $out != *"gen/a.go"* ]]'
setup; mkwt wt-dn feat/dn; pr feat/dn MERGED; printf '/libs/\n' >> "$M/.git/info/exclude"; mkdir -p "$W/libs/gen" "$W/libs/web"; echo x > "$W/libs/gen/a.go"
git -C "$M" config --local --add wtclean.disposable libs/gen/; age "$W"; run
check "a disposable folder inside an ignored folder counts" '[[ $out == *"would remove  $W  feat/dn  #1"* ]]'
echo n > "$W/libs/web/notes.md"; run
check "and another file in that ignored folder still keeps it" '[[ $out == *"wt-dn  feat/dn: local files: ignored files that are not build output: libs/web/notes.md (merged #1)"* ]]'
setup; mkwt wt-dg feat/dg; pr feat/dg MERGED; printf '.reports/\n' >> "$M/.git/info/exclude"; mkdir "$W/.reports"; echo r > "$W/.reports/r.md"; age "$W"
git config --global wtclean.disposable .reports/; run; git config --global --unset-all wtclean.disposable
check "wtclean.disposable in the global config does not count" '[[ $out == *"wt-dg  feat/dg: local files: ignored files that are not build output: .reports/r.md (merged #1)"* ]] && [[ $out != *"(wtclean.disposable)"* ]]'
setup; for v in /abs/ ../up/ a/../b ./ a//b "" .reports/; do git -C "$M" config --local --add wtclean.disposable "$v"; done; run
check "an empty, absolute or .. value is skipped" '[[ $out == *"repo $M (o/r)${NL}  build output  .reports/ (wtclean.disposable)${NL}"* ]]'
setup; git init -q -b main "$T/r/subsrc"; echo s > "$T/r/subsrc/s.txt"; git -C "$T/r/subsrc" add -A; git -C "$T/r/subsrc" commit -qm s
mkwt wt-sub feat/sub; git -C "$W" -c protocol.file.allow=always submodule add -q "$T/r/subsrc" sub; git -C "$W" commit -qm sub; git -C "$W" push -q
pr feat/sub MERGED; age "$W"; run
check "an initialized submodule keeps it" '[[ $out == *"wt-sub  feat/sub: initialized submodules"* ]]'
setup; mkwt wt-new feat/new; pr feat/new MERGED; touch "$(git -C "$W" rev-parse --path-format=absolute --git-path index)"; run
check "a worktree touched in the last 24 hours is kept" '[[ $out == *"wt-new  feat/new: touched in the last 24 hours"* ]]'
setup; mkwt wt-q feat/q; pr feat/q MERGED; run; run
check "a dry run leaves the index alone, so a second run still would remove it" '[[ $out == *"would remove  $T/r/wt-q"* ]]'
setup; mkwt wt-ag feat/ag; pr feat/ag MERGED; orca_row "$W" agents=1 state=done; run
check "an Orca agent in the done state keeps it" '[[ $out == *"wt-ag  feat/ag: in use: 1 agents in Orca"* ]]'
setup; mkwt wt-term feat/term; pr feat/term MERGED; orca_row "$W" live=1; run
check "a live terminal keeps it" '[[ $out == *"wt-term  feat/term: in use: 1 live terminals"* ]]'
setup; mkwt wt-unv feat/unv; pr feat/unv MERGED; orca_row "$W" unverifiable=1; run
check "terminals Orca cannot verify keep it" '[[ $out == *"wt-unv  feat/unv: in use: terminals Orca cannot verify"* ]]'
setup; mkwt wt-pty feat/pty; pr feat/pty MERGED; orca_row "$W" attached=1; run
check "an attached terminal keeps it" '[[ $out == *"wt-pty  feat/pty: in use: a terminal is attached"* ]]'
setup; mkwt wt-par feat/par; pr feat/par MERGED; orca_row "$T/r/child" agents=1 id=CHILD; orca_row "$W" children=CHILD; run
check "a child workspace with an agent keeps its parent" '[[ $out == *"wt-par  feat/par: in use: a child workspace has an agent"* ]]'
setup; mkwt wt-par2 feat/par2; pr feat/par2 MERGED; orca_row "$W" children=MISSING; run
check "a child workspace Orca did not list keeps its parent" '[[ $out == *"wt-par2  feat/par2: in use: a child workspace Orca did not list"* ]]'
setup; mkwt wt-idle feat/idle; pr feat/idle MERGED; orca_row "$W"; run
check "an idle Orca workspace would go" '[[ $out == *"would remove  $T/r/wt-idle"* ]]'
setup; mkwt wt-proc feat/proc; pr feat/proc MERGED; (cd "$W" && exec sleep 300) & P=$!; sleeping "$P"; run; kill "$P"
check "a process working inside keeps it" '[[ $out == *"wt-proc  feat/proc: in use: process $P (sleep) works in it"* ]]'
setup; mkwt wt-pre feat/pre; pr feat/pre MERGED; mkdir -p "$T/r/wt-pre2"; (cd "$T/r/wt-pre2" && exec sleep 300) & P=$!; sleeping "$P"; run; kill "$P"
check "a process in a sibling path that shares the prefix does not count" '[[ $out == *"would remove  $T/r/wt-pre  "* ]]'
setup; mkwt wt-self feat/self; pr feat/self MERGED; WD=$W run
check "running wtclean inside a worktree keeps that worktree" '[[ $out == *"wt-self  feat/self: in use: process"* ]]'
# Without /proc (WTCLEAN_PROC_ROOT names a missing directory), wtclean asks lsof, as on macOS.
setup; mkwt wt-lsof feat/lsof; pr feat/lsof MERGED; mkdir "$W/sub"; PATH="$T/lsofbin:$PATH" WTCLEAN_PROC_ROOT=$T/noproc FAKE_LSOF_CWD=$W/sub run
check "without /proc, a process that lsof shows inside keeps it" '[[ $out == *"wt-lsof  feat/lsof: in use: process 4242 (fake proc) works in it"* ]] && grep -qxF -- "-w -d cwd -F pcn" "$FAKE/lsof.log"'
setup; mkwt wt-lsof feat/lsof; pr feat/lsof MERGED; PATH="$T/lsofbin:$PATH" WTCLEAN_PROC_ROOT=$T/noproc run
check "without /proc, a worktree that lsof shows no process in would go" '[[ $out == *"would remove  $T/r/wt-lsof"* ]] && [ -s "$FAKE/lsof.log" ]'
setup; mkwt wt-lsof feat/lsof; pr feat/lsof MERGED; PATH="$T/lsofbin:$PATH" WTCLEAN_PROC_ROOT=$T/noproc FAKE_LSOF=fail run
check "without /proc, an lsof that fails is an error" '[ $rc -eq 2 ] && [[ $out == *"cannot list processes: lsof exited 1"* ]]'
setup; mkwt wt-lsof feat/lsof; pr feat/lsof MERGED; PATH="$T/lsofbin:$PATH" WTCLEAN_PROC_ROOT=$T/noproc FAKE_LSOF=partial run --apply
check "without /proc, an lsof that lists some processes and then fails is an error, and nothing goes" '[ $rc -eq 2 ] && [ -d "$W" ] && [[ $out == *"cannot list processes: lsof exited 1"* ]]'
if command -v lsof >/dev/null; then
  setup; mkwt wt-rl feat/rl; pr feat/rl MERGED; (cd "$W" && exec sleep 300) & P=$!; sleeping "$P"; WTCLEAN_PROC_ROOT=$T/noproc run; kill "$P"
  check "the real lsof finds a process inside" '[[ $out == *"wt-rl  feat/rl: in use: process $P (sleep) works in it"* ]]'
fi
setup; mkwt wt-ln feat/ln; pr feat/ln MERGED; ln -s "$T/r" "$T/rl"; orca_row "$T/rl/wt-ln" agents=1; run
check "Orca rows match by real path" '[[ $out == *"wt-ln  feat/ln: in use: 1 agents in Orca"* ]]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; FAKE_ORCA_FAIL=1 run
check "an Orca failure is an error: exit 2" '[ $rc -eq 2 ] && [[ $out == *"Orca is not running"* ]]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; orca_ps_patch 'd["result"]["truncated"] = True'; run
check "a truncated Orca list is an error" '[ $rc -eq 2 ] && [[ $out == *"error"* ]]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; orca_row "$W"; orca_ps_patch 'd["result"]["totalCount"] += 1'; run
check "an Orca list whose count does not match its rows is an error" '[ $rc -eq 2 ]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; orca_row "$W"; orca_ps_patch 'del d["result"]["worktrees"][0]["agents"]'; run
check "an Orca row without its agents field is an error" '[ $rc -eq 2 ]'
setup; mkwt wt-m feat/m; pr feat/m MERGED; orca_ps_patch 'd["result"]["hostScope"]["hostIds"] = ["runtime:other"]'; run
check "an Orca list from another host is an error" '[ $rc -eq 2 ]'
setup; mkwt wt-dup feat/dup; pr feat/dup MERGED; orca_row "$W"; orca_row "$W" id=R2::dup; run
check "a worktree Orca lists twice is kept" '[[ $out == *"wt-dup  feat/dup: Orca lists it more than once"* ]]'
setup; mkwt wt-deep feat/deep; pr feat/deep MERGED; orca_row "$W"; mkdir "$W/pkg"; (cd "$W/pkg" && exec sleep 300) & P=$!; sleeping "$P"; run; kill "$P"
check "a process in a subdirectory keeps a worktree that Orca lists as idle" '[[ $out == *"wt-deep  feat/deep: in use: process $P (sleep) works in it"* ]]'
for f in path worktreeId agents liveTerminalCount unverifiableTerminalCount hasAttachedPty childWorktreeIds; do
  setup; mkwt wt-m feat/m; pr feat/m MERGED; orca_row "$W"; orca_ps_patch "d['result']['worktrees'][0]['$f'] = None"; run
  check "an Orca row with a null $f field is an error" '[ $rc -eq 2 ] && [[ $out == *"missing or unusable field: $f"* ]]'
done
setup; mkwt wt-m feat/m; pr feat/m MERGED; orca_ps_patch 'd["ok"] = False; d["error"] = {"message": "worktree ps failed"}'; run
check "a failed Orca worktree list is an error" '[ $rc -eq 2 ] && [[ $out == *"worktree ps failed"* ]]'
setup; mkwt wt-h feat/h; pr feat/h MERGED; run --apply
check "apply removes a hidden worktree with git, without --force" '[ $rc -eq 0 ] && [ ! -d "$W" ] && grep -q "worktree remove $W" "$FAKE/git.log" && ! grep -q -- "--force" "$FAKE/git.log"'
check "apply deletes the branch at the PR head and prints its SHA" '! git -C "$M" rev-parse -q --verify refs/heads/feat/h >/dev/null && [[ $out == *"deleted branch feat/h (was ${H:0:10})"* ]]'
check "apply leaves the remote branch alone" '[ -n "$(git -C "$M" ls-remote origin refs/heads/feat/h)" ]'
check "apply never prunes" '! grep -q "worktree prune" "$FAKE/git.log"'
check "apply deletes the branch only if it is still at the PR head" 'grep -q "update-ref -d refs/heads/feat/h $H" "$FAKE/git.log"'
check "the last line counts removals" '[ "$(last)" = "wtclean: 1 removed, 0 kept (0 merged), 0 errors" ]'
setup; mkwt wt-t1 feat/t1; pr feat/t1 MERGED; mkwt wt-t2 feat/t2; pr feat/t2 MERGED; FAKE_GIT_TERM="worktree remove $T/r/wt-t2" run --apply
check "a run stopped by SIGTERM still shows the removal before it" '[ $rc -eq 143 ] && [ -d "$T/r/wt-t2" ] && [[ $out == *"removed       $T/r/wt-t1  feat/t1  #1; deleted branch feat/t1"* ]]'
setup; mkwt wt-k1 feat/k1; mkwt wt-k2 feat/k2; pr feat/k2 MERGED; run
check "removals come before kept lines in the report" '[[ $out == *"would remove  $T/r/wt-k2  feat/k2"*"kept          $T/r/wt-k1  feat/k1: no merged pull request"* ]]'
setup; mkwt wt-o feat/o; pr feat/o MERGED; orca_row "$W"; run --apply
check "apply removes an Orca worktree through Orca, by id" '[ ! -d "$W" ] && grep -q -- "worktree rm --worktree id:R1::$W --json" "$FAKE/orca.log"'
setup; mkwt wt-ob feat/ob; pr feat/ob MERGED; orca_row "$W"; FAKE_ORCA_DELETES_BRANCH=1 run --apply
check "a branch Orca already deleted is reported, not an error" '[ $rc -eq 0 ] && [[ $out == *"branch feat/ob was already deleted"* ]]'
setup; mkwt wt-behind feat/behind; OLD=$H; echo y >> "$W/a.txt"; git -C "$W" commit -qam more; git -C "$W" push -q
pr feat/behind MERGED; git -C "$W" reset -q --hard "$OLD"; age "$W"; run --apply
check "a worktree behind the PR head goes, and its branch stays" '[ ! -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/behind >/dev/null && [[ $out == *"kept branch feat/behind: it is at ${OLD:0:7}, not the PR head"* ]]'
setup; mkwt wt-late feat/late; pr feat/late MERGED; orca_row "$W"; FAKE_PS2_TOUCH="$W/late.txt" run --apply
check "a file that appears after the first checks keeps the worktree" '[ -d "$W" ] && [ -e "$W/late.txt" ] && [[ $out == *"wt-late  feat/late: local files"* ]]'
setup; mkwt wt-ag feat/ag; pr feat/ag MERGED; orca_row "$W"
FAKE_PS2_PY='d = json.load(open(fake + "/ps.json")); d["result"]["worktrees"][0]["agents"] = [{"state": "working"}]; json.dump(d, open(fake + "/ps.json", "w"))' run --apply
check "an agent that appears after the scan keeps it" '[ -d "$W" ] && [[ $out == *"wt-ag  feat/ag: in use: 1 agents in Orca (merged #1)"* ]] && ! grep -q "worktree rm" "$FAKE/orca.log"'
setup; mkwt wt-24 feat/24; pr feat/24 MERGED; orca_row "$W"
FAKE_PS2_PY="os.utime('$(git -C "$W" rev-parse --path-format=absolute --git-path index)')" run --apply
check "a worktree touched after the scan keeps it" '[ -d "$W" ] && [[ $out == *"wt-24  feat/24: touched in the last 24 hours (merged #1)"* ]]'
setup; mkwt wt-sm feat/sm; pr feat/sm MERGED; orca_row "$W"
FAKE_PS2_PY="os.makedirs('$(git -C "$W" rev-parse --path-format=absolute --git-path modules)')" run --apply
check "a submodule that appears after the scan keeps it" '[ -d "$W" ] && [[ $out == *"wt-sm  feat/sm: initialized submodules (merged #1)"* ]]'
setup; mkwt wt-host feat/host; pr feat/host MERGED; git -C "$M" worktree add -q -b feat/inner "$W/node_modules/wt-b" origin/main
echo keep > "$W/node_modules/wt-b/precious.txt"; run --apply
check "another checkout in its ignored build folder keeps it, and all of it stays" '[ -e "$W/node_modules/wt-b/precious.txt" ] && [[ $out == *"wt-host  feat/host: another checkout lies inside it: $W/node_modules/wt-b (merged #1)"* ]]'
setup; mkwt wt-fold feat/fold; pr feat/fold MERGED; mkdir "$W/pkg"; orca_row "$W/pkg"; run --apply
check "an idle Orca workspace inside it keeps it" '[ -d "$W/pkg" ] && [[ $out == *"wt-fold  feat/fold: an Orca workspace lies inside it: $W/pkg (merged #1)"* ]]'
setup; mkwt wt-anc feat/anc; pr feat/anc MERGED; orca_row "$T/r"; run
check "an Orca workspace in a folder above it does not keep it" '[[ $out == *"would remove  $T/r/wt-anc  feat/anc"* ]]'
setup; mkwt main/.wt/wt-low feat/low; pr feat/low MERGED; run
check "a worktree inside its main checkout can still go" '[[ $out == *"would remove  $T/r/main/.wt/wt-low  feat/low"* ]]'
setup; mkwt wt-lat feat/lat; pr feat/lat MERGED
FAKE_PS2_PY="subprocess.run([os.environ['REAL_GIT'], '-C', '$M', 'worktree', 'add', '-q', '-b', 'feat/lat2', '$W/node_modules/wt-c', 'origin/main'])" run --apply
check "a checkout added inside it after the scan keeps it" '[ -d "$W/node_modules/wt-c" ] && [[ $out == *"wt-lat  feat/lat: another checkout lies inside it: $W/node_modules/wt-c (merged #1)"* ]]'
setup; mkwt wt-ref feat/ref; pr feat/ref MERGED; orca_row "$W"; FAKE_ORCA_RM_FAIL=1 run --apply
check "an Orca failure during removal stops the run with an error" '[ $rc -eq 2 ] && [ -d "$W" ] && [[ $out == *"error"*"refused"* ]]'
check "an Orca removal failure names the worktree" '[[ $out == *"error         $M: $W: refused"* ]]'
setup; mkwt wt-bn feat/bn; pr feat/bn MERGED; mkdir "$FAKE/vbin"; ln -s "$T/bin/git" "$T/bin/gh" "$T/sysbin/python3" "$FAKE/vbin/"
: > "$FAKE/git.log"; out=$(cd "$WD" && env -u ORCA_CLI_COMMAND PATH="$FAKE/vbin" FAKE_GIT_VANISH="rev-parse --verify --quiet refs/heads/feat/bn" "$TOOL" --apply 2>&1); rc=$?
check "a branch check that fails after a removal still reports the removal" '[ $rc -eq 0 ] && [ ! -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/bn >/dev/null && [[ $out == *"removed       $W  feat/bn  #1; branch feat/bn: not checked (cannot run git: "* ]] && [ "$(last)" = "wtclean: 1 removed, 0 kept (0 merged), 0 errors" ]'
setup; mkwt wt-lf feat/lf; pr feat/lf MERGED; FAKE_GIT_LIST_FAIL="config --get remote.origin.url" run
check "a git worktree list that fails during the scan is an error that names the repo" '[ $rc -eq 2 ] && [[ $out == *"error         $M: git worktree list failed in $M (exit 128): fatal: broken worktree entry"* ]] && [ "$(last)" = "wtclean: 0 to remove, 0 kept (0 merged), 1 errors" ]'
setup; mkwt wt-bl feat/bl; pr feat/bl MERGED; FAKE_GIT_LIST_FAIL="rev-parse --verify --quiet refs/heads/feat/bl" run --apply
check "a git worktree list that fails in the branch step keeps the branch, with no update-ref" '[ $rc -eq 0 ] && [ ! -d "$W" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/bl >/dev/null && ! grep -q "update-ref" "$FAKE/git.log" && [[ $out == *"removed       $W  feat/bl  #1; branch feat/bl: not checked (git worktree list failed in $M (exit 128): fatal: broken worktree entry)"* ]]'
setup; mkwt wt-noop feat/noop; pr feat/noop MERGED; orca_row "$W"; FAKE_ORCA_RM_NOOP=1 run --apply
check "Orca says removed but the directory stays: an error" '[ $rc -eq 2 ] && [ -d "$W" ] && [[ $out == *"error"*"still there"* ]]'
setup; mkwt wt-dir feat/dir; pr feat/dir MERGED; orca_row "$W"; FAKE_ORCA_RM_DIRONLY=1 run --apply
check "Orca deletes the directory but git still lists it: an error" '[ $rc -eq 2 ] && [ ! -d "$W" ] && [[ $out == *"error"*"still there"* ]]'
setup; mkwt wt-gr feat/gr; pr feat/gr MERGED; FAKE_GIT_REMOVE_FAIL=1 run --apply
check "a git refusal keeps the worktree, not an error" '[ $rc -eq 0 ] && [ -d "$W" ] && [[ $out == *"wt-gr  feat/gr: git refused the removal: fatal: refused"* ]]'
check "a git refusal counts as kept and merged" '[ "$(last)" = "wtclean: 0 removed, 1 kept (1 merged), 0 errors" ]'
setup; mkwt wt-gn feat/gn; pr feat/gn MERGED; FAKE_GIT_REMOVE_NOOP=1 run --apply
check "git exits 0 but the directory stays: kept, not removed" '[ $rc -eq 0 ] && [ -d "$W" ] && [[ $out == *"wt-gn  feat/gn: git refused the removal: still present (merged #1)"* ]]'
setup; mkwt wt-s1 feat/s; pr feat/s MERGED; git -C "$M" worktree add -q -f "$T/r/wt-s2" feat/s; run --apply
check "a branch another worktree has checked out is kept" '[ ! -d "$T/r/wt-s1" ] && git -C "$M" rev-parse -q --verify refs/heads/feat/s >/dev/null && [[ $out == *"kept branch feat/s: another worktree has it checked out"* ]]'
setup; mkwt wt-c feat/c; pr feat/c MERGED; run --check
check "--check with something to remove: exit 0, one line, no change" '[ $rc -eq 0 ] && [ "$out" = "wtclean: 1 can go, 0 errors" ] && [ -d "$W" ]'
setup; mkwt wt-c feat/c; run --check
check "--check with nothing to do: exit 1" '[ $rc -eq 1 ] && [ "$out" = "wtclean: 0 can go, 0 errors" ]'
setup; mkwt wt-c feat/c; pr feat/c MERGED; FAKE_GH_FAIL=1 run --check
check "--check after a tool error: exit 0" '[ $rc -eq 0 ] && [ "$out" = "wtclean: 0 can go, 1 errors" ]'

echo "$pass passed, $fail failed"
rm -rf "$T"
[ "$fail" -eq 0 ]
