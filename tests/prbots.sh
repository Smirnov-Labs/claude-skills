#!/usr/bin/env bash
# Sandbox test for prbots: a fake `gh` on PATH serves canned GraphQL snapshots of one
# PR (acme/webapp#42), so it never talks to GitHub. A snapshot is one moment of the
# PR's Codex comments and threads. After prbots comments, each poll swaps in the next
# snapshot from a queue, which plays Codex answering "@codex review". The last checks
# run prland against the same fake, through this prbots.
# `prbots list` sends batched queries; the fake hands those to a small Python GitHub
# that answers from a made-up database of PRs in two repos, with pages, missing PRs and
# rate limits.
#   tests/prbots.sh                  test this checkout's script
#   TOOL=/path/to/prbots tests/...   test another copy
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOOL=${TOOL:-$ROOT/skills/watching-pr-bot-reviews/bin/prbots}
PRLAND=${PRLAND:-$ROOT/skills/pr-land/bin/prland}
T=$(mktemp -d /tmp/prbots-test.XXXXXX)
export FAKE=$T/fake
unset GH_HOST PRBOTS_CODEX_LOGIN PRBOTS_SAR_LOGIN
pass=0 fail=0 out="" rc=0 took=0
check() { if eval "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; echo "     exit $rc after ${took}s, output was: $out"; fi; }
run() { local t0=$SECONDS; out=$(cd "$T" && "$TOOL" "$@" 2>&1); rc=$?; took=$((SECONDS - t0)); }
land() { out=$(cd "$T" && "$PRLAND" "$@" 2>&1); rc=$?; took=0; }
has() { [[ $out == *"$1"* ]]; }
json() { printf '%s' "$out" | jq -e "$1" >/dev/null 2>&1; }
use() { rm -f "$FAKE"/*.log "$FAKE/queue"; cp "$FAKE/snap/$1.json" "$FAKE/page.json"; }
comments() { if [ -e "$FAKE/comments.log" ]; then wc -l < "$FAKE/comments.log" | tr -d ' '; else echo 0; fi; }

mkdir -p "$T/bin" "$FAKE/snap"
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
# `api graphql` prints $FAKE/page.json, after swapping in the next snapshot named in
# $FAKE/queue. `pr comment` logs the comment and loads the names in $FAKE_THEN into the queue.
# Each GraphQL call adds a line to $FAKE/calls.log. `prbots list` queries go to list-gh.py.
# FAKE_GH_FAIL=ratelimit: every API call is over the rate limit. =network: no answer at all.
case ${FAKE_GH_FAIL:-} in
  ratelimit)
    case "$1 $2" in "api graphql")
      echo '{"errors":[{"type":"RATE_LIMITED","code":"graphql_rate_limit","message":"API rate limit already exceeded for user ID 1."}]}' ;; esac
    echo "gh: API rate limit already exceeded for user ID 1. (HTTP 403)" >&2; exit 1 ;;
  network) echo "error connecting to api.github.com" >&2; exit 1 ;;
esac
case "$1 $2" in
  "api graphql")
    case "$*" in *mergeQueue*) echo '{"data":{"repository":{"mergeQueue":null}}}'; exit 0 ;; esac
    echo call >> "$FAKE/calls.log"
    case "$*" in *"fragment PR on PullRequest"* | *"node(id:"*) exec python3 -I "$FAKE/list-gh.py" "$@" ;; esac
    case "$*" in *'pullRequest(number:$p)'*) ;; *) echo "fake gh: a query it does not know: $*" >&2; exit 9 ;; esac
    case "${FAKE_NO_ACTIONS:-} $*" in 1*workflowRun*)   # a token that may not read Actions
      echo '{"data":null,"errors":[{"type":"FORBIDDEN","path":["repository","pullRequest","commits"],"message":"Resource not accessible by integration"}]}'
      echo "gh: Resource not accessible by integration" >&2; exit 1 ;; esac
    if [ -s "$FAKE/queue" ]; then
      read -r next < "$FAKE/queue"
      tail -n +2 "$FAKE/queue" > "$FAKE/queue.new"; mv "$FAKE/queue.new" "$FAKE/queue"
      cp "$FAKE/snap/$next.json" "$FAKE/page.json"
    fi
    cat "$FAKE/page.json" ;;
  "pr comment")
    printf '%s\n' "$*" >> "$FAKE/comments.log"
    for s in ${FAKE_THEN:-}; do echo "$s"; done > "$FAKE/queue" ;;
  "pr view") cat "$FAKE/prview.json" ;;
  "pr merge") printf '%s\n' "$*" >> "$FAKE/merge.log" ;;
  "api repos/acme/webapp/actions/workflows"*)   # FAKE_WF_FAIL: the HTTP status this read fails with
    case ${FAKE_WF_FAIL:-} in
      403) echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2; exit 1 ;;
      ?*) echo "gh: HTTP $FAKE_WF_FAIL: Bad Gateway (https://api.github.com/repos/acme/webapp/actions/workflows)" >&2; exit 1 ;;
    esac ;;
  "repo view") echo acme/webapp ;;
  *) echo "fake gh: unexpected: $*" >&2; exit 9 ;;
esac
EOF
for c in sudo systemctl; do printf '#!/bin/sh\necho "fake %s: not expected here" >&2\nexit 9\n' "$c" > "$T/bin/$c"; done
chmod +x "$T/bin"/*
ln -s "$TOOL" "$T/bin/prbots"   # prland calls prbots from PATH
export PATH="$T/bin:$PATH"

# The snapshots. HEAD 56d1b7b was committed before the PR opened, so Codex ran on its own
# when the PR opened. Codex's summary comment is edited in place: its state JSON and its
# Code Review row are written here the way Codex writes them.
cat > "$T/snap.py" <<'PY'
import json, os, sys
HEAD, OLD = "56d1b7b" + "0" * 33, "3c1f9e2" + "0" * 33
CODEX, URL = "chatgpt-codex-connector", "https://github.com/acme/webapp/pull/42"

def summary(status, at, findings=None, sha=HEAD):
    st = {"code_review": {"commit_sha": sha, "has_any_findings": findings, "has_unresolved_findings": findings, "status": status},
          "security_review": {"commit_sha": None, "has_any_findings": None, "has_unresolved_findings": None, "status": None}}
    when = '<relative-time datetime="%s">%s</relative-time>' % (at, at)
    cell = {"failed": "❌ **Failed** %s<br/>We couldn’t complete this review. Comment `@codex review` to try again." % when,
            "running": "⏳ **Running** %s" % when, "completed": "✅ **Completed** %s" % when}[status]
    body = ("<!-- codex-pull-request-review-summary -->\n<!-- codex-review-state:v1 %s -->\n\n"
            "| | Status | Commit | Trigger |\n|---|---|---|---|\n| 📝 **Code Review** | %s | `%s` | PR opened |\n"
            % (json.dumps(st, separators=(",", ":")), cell, sha[:7]))
    return {"author": {"login": CODEX}, "createdAt": "2026-10-20T09:56:00Z", "url": URL + "#issuecomment-1", "body": body}

def limit(at):   # the comment Codex posts when it is over its usage limit
    return {"author": {"login": CODEX}, "createdAt": at, "url": URL + "#issuecomment-2",
            "body": "You have reached your Codex usage limits for code reviews. You can see your limits in the "
                    "[Codex usage dashboard](https://chatgpt.com/codex/cloud/settings/usage). To continue using code "
                    "reviews, add credits to your account and enable them for code reviews in your "
                    "[settings](https://chatgpt.com/settings/code-review)."}

def ask(at):
    return {"author": {"login": "dev"}, "createdAt": at, "url": URL + "#issuecomment-3", "body": "@codex review"}

def finding(sev):
    body = ("**<sub><sub>![%s Badge](https://img.shields.io/badge/%s-yellow?style=flat)</sub></sub>  Expire refresh "
            "tokens on logout**\n\nLogout leaves the refresh token valid.\n\nUseful? React with 👍 / 👎.\n"
            "<!-- codex-code-review-finding -->" % (sev, sev))
    return {"isResolved": False, "isOutdated": False, "comments": {"nodes": [{"author": {"login": CODEX},
            "path": "src/auth/session.ts", "line": 51, "originalLine": 51, "body": body, "originalCommit": {"oid": HEAD}}]}}

FINDINGS = [(51, "Expire refresh tokens on logout", "Logout leaves the refresh token valid."),
            (64, "Clear the session cookie on logout", "The cookie outlives the session.")]

def finding_comment(at, sha=HEAD, sevs=("P2", "P2")):   # a review's findings in one plain PR comment, no threads
    blocks = ["https://github.com/acme/webapp/blob/%s/src/auth/session.ts#L%d-L%d\n**<sub><sub>![%s Badge]"
              "(https://img.shields.io/badge/%s-yellow?style=flat)</sub></sub>  %s**\n\n%s" % (sha, n, n + 2, sev, sev, title, text)
              for (n, title, text), sev in zip(FINDINGS, sevs)]
    body = ("<!-- codex-code-review-finding:v1 -->\n\n\n### 💡 Codex Review\n\n" + "\n\n---\n\n".join(blocks)
            + "\n    \n\n<details> <summary>ℹ️ About Codex in GitHub</summary>\n<br/>\n\n"
              "If Codex has suggestions, it will comment; otherwise it will react with 👍.\n\n</details>")
    return {"author": {"login": CODEX}, "createdAt": at, "url": URL + "#issuecomment-4", "body": body}

def unbadged(at):   # a finding comment whose finding has no P0–P3 badge
    body = ("<!-- codex-code-review-finding:v1 -->\n\n### 💡 Codex Review\n\n"
            "https://github.com/acme/webapp/blob/%s/src/auth/session.ts#L51-L53\n"
            "**Expire refresh tokens on logout**\n\nLogout leaves the refresh token valid.\n" % HEAD)
    return {"author": {"login": CODEX}, "createdAt": at, "url": URL + "#issuecomment-4", "body": body}

def reply(at):   # a person answers the finding comment
    return {"author": {"login": "dev"}, "createdAt": at, "url": URL + "#issuecomment-6",
            "body": "Both are fixed in the next commit. Re: " + URL + "#issuecomment-4"}

def receipt(at, sha=HEAD):   # the plain comment of a review that found nothing
    return {"author": {"login": CODEX}, "createdAt": at, "url": URL + "#issuecomment-5",
            "body": "<!-- codex-review-receipt:v1 -->\n\nCodex Review: Didn't find any major issues. Nice work!\n\n"
                    "**Reviewed commit:** `%s`\n" % sha[:10]}

def page(comments, threads=(), committed="2026-10-20T09:50:00Z", **pr_fields):
    pr = {"number": 42, "url": URL, "title": "Fix session timeout", "state": "OPEN", "isDraft": False,
          "createdAt": "2026-10-20T09:55:00Z", "updatedAt": "2026-10-20T10:14:00Z", "mergedAt": None, "closedAt": None,
          "headRefName": "fix/session-timeout", "headRefOid": HEAD, "baseRefName": "main", "author": {"login": "dev"},
          "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": "APPROVED",
          "ready": {"nodes": []}, "forced": {"nodes": []},
          "commits": {"nodes": [{"commit": {"id": "C_head", "oid": HEAD, "committedDate": committed, "statusCheckRollup": None}}]},
          "reviews": {"nodes": []}, "reviewThreads": {"nodes": list(threads)},
          "comments": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": comments}}
    pr.update(pr_fields)
    return {"data": {"repository": {"pullRequest": pr}}}

FAILED = summary("failed", "2026-10-20T10:03:19.112779Z", True)   # failed, yet the flags say findings
LIMIT, ASK = limit("2026-10-20T10:03:21Z"), ask("2026-10-20T10:10:00Z")
DONE = "2026-10-20T10:14:00Z"
snaps = {
    "failed": page([FAILED, LIMIT]),                                     # the usage limit, on PR open
    "failed-nolimit": page([FAILED]),                                    # failed, cause unknown
    "failed-stale-limit": page([limit("2026-10-20T09:40:00Z"), FAILED]),  # that limit comment predates HEAD
    "failed-older": page([summary("failed", "2026-10-20T09:45:00Z", True, OLD)]),
    "failed-asked": page([FAILED, LIMIT, ASK]),                          # a retry asked for, no answer yet
    # a quick retry: before the usage-limit comment lands, or in the same second as the failure
    "late-limit": page([FAILED, ask("2026-10-20T10:03:20Z"), limit("2026-10-20T10:03:21Z")]),
    "same-second": page([FAILED, ask("2026-10-20T10:03:19Z")]),
    "failed-again": page([summary("failed", "2026-10-20T10:10:30.5Z", True), LIMIT, ASK, limit("2026-10-20T10:10:31Z")]),
    "running": page([summary("running", "2026-10-20T10:10:20Z"), LIMIT, ASK]),
    "clean": page([summary("completed", DONE, False), LIMIT, ASK]),
    "findings": page([summary("completed", DONE, True)], [finding("P2")]),
    "findings-unlisted": page([summary("completed", DONE, True)]),       # threads past the last 50
    "pushed": page([], committed="2026-10-20T10:20:00Z"),                 # HEAD pushed after the PR opened
    # findings in a plain comment: alone (no summary yet), and next to the summary's state
    "comment-findings": page([finding_comment("2026-10-20T10:05:00Z")]),
    "comment-findings-p1": page([summary("completed", DONE, True), finding_comment(DONE, sevs=("P1", "P2"))]),
    "comment-unbadged": page([unbadged("2026-10-20T10:05:00Z")]),
    "comment-replied": page([finding_comment("2026-10-20T10:05:00Z"), reply("2026-10-20T10:08:00Z")]),
    "receipt": page([receipt(DONE)]),
    "comment-then-receipt": page([finding_comment("2026-10-20T10:05:00Z"), receipt(DONE)]),
    # findings on an older commit; Codex then reviewed HEAD clean, or flagged findings but posted none
    "comment-older-clean": page([summary("completed", DONE, False), finding_comment("2026-10-20T09:57:00Z", OLD)]),
    "comment-older-open": page([summary("completed", DONE, True), finding_comment("2026-10-20T09:57:00Z", OLD)]),
    # the header line: a draft, a merged PR (GitHub still says CONFLICTING, which means nothing then),
    # a conflict, mergeability not computed yet, and a title past 60 characters
    "hdr-draft": page([summary("completed", DONE, False)], isDraft=True, mergeStateStatus="DRAFT", reviewDecision="REVIEW_REQUIRED"),
    "hdr-merged": page([summary("completed", DONE, False)], state="MERGED", mergedAt="2026-10-21T14:02:09Z",
                       closedAt="2026-10-21T14:02:09Z", mergeable="CONFLICTING", mergeStateStatus="DIRTY"),
    "hdr-conflict": page([summary("completed", DONE, False)], mergeable="CONFLICTING", mergeStateStatus="DIRTY",
                         reviewDecision="CHANGES_REQUESTED"),
    "hdr-unknown": page([summary("completed", DONE, False)], mergeable="UNKNOWN", mergeStateStatus="UNKNOWN", reviewDecision=None,
                        title="Rework the session store so that refresh tokens expire on logout and on idle"),
}
for name, snap in snaps.items():
    json.dump(snap, open(os.path.join(sys.argv[1], "snap", name + ".json"), "w"))
json.dump({"number": 42, "title": "Fix session timeout", "state": "OPEN", "isDraft": False, "headRefName": "fix/session-timeout",
           "headRefOid": HEAD, "baseRefName": "main", "url": URL, "isCrossRepository": False, "mergeCommit": None,
           "autoMergeRequest": None}, open(os.path.join(sys.argv[1], "prview.json"), "w"))
PY
python3 -I "$T/snap.py" "$FAKE" || { echo "could not write the snapshots"; exit 1; }

# A small GitHub for `prbots list`: it answers the batched queries from $FAKE/db.json. It knows
# three shapes: named PRs (aliases p0, p1, …), a search page, and the next page of one PR's
# threads (t0, …) or checks (c0, …). FAKE_PAGE sets its page size, so a few threads make pages.
# FAKE_NESTED_NOT_FOUND=1: a NOT_FOUND inside the first named PR's data. FAKE_DROP_PAGES=1: next
# pages come back null.
cat > "$FAKE/list-gh.py" <<'PY'
import json, os, re, sys
FAKE = os.environ["FAKE"]
db = json.load(open(os.path.join(FAKE, "db.json")))
PAGE = int(os.environ.get("FAKE_PAGE", "100"))
args, v = sys.argv[3:], {}
for flag, kv in zip(args[::2], args[1::2]):
    if flag in ("-f", "-F"):
        k, _, val = kv.partition("=")
        v[k] = val
q = v["query"]
prs = {(p["repo"].lower(), p["number"]): p for p in db["prs"]}
repos = {p["repo"].lower() for p in db["prs"]}
pr_id = lambda p: "PR_%s_%d" % (p["repo"].replace("/", "_"), p["number"])
commit_id = lambda p: "C_" + p["head"]

def window(items, size, after):
    start = int(after.split(":")[1]) if after else 0
    more = start + size < len(items)
    return items[start:start + size], {"hasNextPage": more, "endCursor": "cur:%d" % (start + size) if more else None}

def threads(p, after=None):
    nodes, info = window([{"isResolved": r} for r in p["threads"]], PAGE, after)
    return {"totalCount": len(p["threads"]), "pageInfo": info, "nodes": nodes}

def checks(p, after=None):
    nodes, info = window(p["checks"], PAGE, after)
    return {"pageInfo": info, "nodes": nodes}

def node(p):
    rollup = {"contexts": checks(p)} if p["checks"] else None   # GitHub says null when a commit has no checks
    return {"id": pr_id(p), "number": p["number"], "url": "https://github.com/%s/pull/%d" % (p["repo"], p["number"]),
            "title": p["title"], "state": p["state"], "isDraft": p.get("draft", False),
            "createdAt": p["updated"], "updatedAt": p["updated"], "mergedAt": p.get("mergedAt"), "closedAt": p.get("closedAt"),
            "headRefName": "topic", "headRefOid": p["head"], "baseRefName": "main",
            "mergeable": p["mergeable"], "mergeStateStatus": p["mergeState"], "reviewDecision": p.get("review"),
            "author": {"login": p["author"]}, "repository": {"nameWithOwner": p["repo"]},
            "commits": {"nodes": [{"commit": {"id": commit_id(p), "oid": p["head"], "statusCheckRollup": rollup}}]},
            "reviewThreads": threads(p)}

data, errors = {}, []
if "search(" in q:
    s = v["q"]
    open(os.path.join(FAKE, "search.log"), "a").write(s + "\n")
    want = [r.lower() for r in re.findall(r"repo:(\S+)", s)]
    state = next((w for w in ("open", "closed", "merged") if "is:" + w in s.split()), "all")
    author = (re.findall(r"author:(\S+)", s) or [None])[0]
    author = db["viewer"] if author == "@me" else author
    ok = {"open": ("OPEN",), "closed": ("CLOSED", "MERGED"), "merged": ("MERGED",), "all": ("OPEN", "CLOSED", "MERGED")}[state]
    hits = sorted((p for p in db["prs"] if p["repo"].lower() in want and p["state"] in ok and author in (None, p["author"])),
                  key=lambda p: p["updated"], reverse=True)
    nodes, info = window(hits, int(v["n"]), v.get("c"))
    data["search"] = {"issueCount": len(hits), "pageInfo": info, "nodes": [node(p) for p in nodes]}
for alias, owner, name, num in re.findall(r'(p\d+): repository\(owner:"([^"]+)",name:"([^"]+)"\)\{pullRequest\(number:(\d+)\)', q):
    key = ((owner + "/" + name).lower(), int(num))
    if key[0] not in repos:
        data[alias] = None
        errors.append({"type": "NOT_FOUND", "path": [alias], "message": "Could not resolve to a Repository with the name '%s/%s'." % (owner, name)})
    elif key not in prs:
        data[alias] = {"pullRequest": None}
        errors.append({"type": "NOT_FOUND", "path": [alias, "pullRequest"], "message": "Could not resolve to a PullRequest with the number of %s." % num})
    else:
        data[alias] = {"pullRequest": node(prs[key])}
        if alias == "p0" and os.environ.get("FAKE_NESTED_NOT_FOUND"):
            data[alias]["pullRequest"]["commits"] = None
            errors.append({"type": "NOT_FOUND", "path": [alias, "pullRequest", "commits"], "message": "Could not resolve to a node."})
by_id = {pr_id(p): p for p in db["prs"]}
by_commit = {commit_id(p): p for p in db["prs"]}
drop = bool(os.environ.get("FAKE_DROP_PAGES"))
for alias, nid, after in re.findall(r'(t\d+): node\(id:"([^"]+)"\)\{\.\.\.on PullRequest\{reviewThreads\(first:\d+,after:"([^"]+)"\)', q):
    t = threads(by_id[nid], after)
    data[alias] = None if drop else {"reviewThreads": {"pageInfo": t["pageInfo"], "nodes": t["nodes"]}}
for alias, cid, after in re.findall(r'(c\d+): node\(id:"([^"]+)"\)\{\.\.\.on Commit\{statusCheckRollup\{contexts\(first:\d+,after:"([^"]+)"\)', q):
    data[alias] = None if drop else {"statusCheckRollup": {"contexts": checks(by_commit[cid], after)}}
if not data:
    sys.stderr.write("fake gh: a query it does not know: %s\n" % q[:200])
    sys.exit(9)
if os.environ.get("FAKE_NO_ACTIONS") and "workflowRun" in q:   # a token that may not read Actions
    errors.append({"type": "FORBIDDEN", "path": [next(iter(data)), "workflowRun"], "message": "Resource not accessible by integration"})
answer = {"data": data}
if errors:
    answer["errors"] = errors
print(json.dumps(answer))
if errors:   # like gh: the answer on stdout, the messages on stderr, exit 1
    sys.stderr.write("gh: " + "\n".join(e["message"] for e in errors) + "\n")
    sys.exit(1)
PY

# The database: dates count back from now, so "3h ago" stays 3h ago. Check runs are named as GitHub
# names them, and get a databaseId that grows in the order they are written here. test on #42 ran
# twice for one event, and the later, passing run is the one that counts; on #44 a queued rerun of
# test replaces a passing run. #10 has 12 threads and 12 checks: at one a page, 11 are read.
cat > "$T/db.py" <<'PY'
import datetime, itertools, json, os, sys
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
ago = lambda **kw: (now - datetime.timedelta(**kw)).strftime("%Y-%m-%dT%H:%M:%SZ")
ids = itertools.count(1000)
def run(name, conclusion, started, status="COMPLETED", workflow="CI", event="pull_request"):
    return {"__typename": "CheckRun", "databaseId": next(ids), "name": name, "status": status,
            "conclusion": conclusion if status == "COMPLETED" else None,
            "startedAt": started, "checkSuite": {"workflowRun": {"event": event, "workflow": {"name": workflow}}}}
def status(context, state):
    return {"__typename": "StatusContext", "context": context, "state": state, "createdAt": ago(hours=1)}
prs = [
    {"repo": "acme/webapp", "number": 42, "title": "Fix session timeout", "state": "OPEN", "author": "dev", "updated": ago(hours=3),
     "head": "56d1b7b" + "1" * 33, "mergeable": "MERGEABLE", "mergeState": "CLEAN", "review": "APPROVED",
     "checks": [run("test", "FAILURE", ago(hours=5)), run("build", "SUCCESS", ago(hours=4)), run("test", "SUCCESS", ago(hours=4)),
                run("triage", "SKIPPED", ago(hours=4), workflow="PR Triaging", event="pull_request_target")],
     "threads": [True, False, True, True, True, True, False]},
    {"repo": "acme/webapp", "number": 43, "title": "Add retries with backoff to the upload worker and its queue", "state": "OPEN",
     "draft": True, "author": "other", "updated": ago(days=2, minutes=5), "head": "a1b2c3d" + "2" * 33,
     "mergeable": "MERGEABLE", "mergeState": "BLOCKED", "review": "REVIEW_REQUIRED",
     "checks": [run("lint", "FAILURE", ago(days=2)), run("e2e", "TIMED_OUT", ago(days=2)), run("unit", "CANCELLED", ago(days=2)),
                run("build", None, ago(days=2), status="IN_PROGRESS")],
     "threads": []},
    {"repo": "acme/webapp", "number": 44, "title": "Bump the HTTP client", "state": "OPEN", "author": "dev", "updated": ago(minutes=20),
     "head": "9f8e7d6" + "3" * 33, "mergeable": "CONFLICTING", "mergeState": "DIRTY", "review": "CHANGES_REQUESTED",
     "checks": [run("build", "SUCCESS", ago(minutes=30)), run("test", "SUCCESS", ago(minutes=30)), run("test", None, None, status="QUEUED"),
                status("ci/deploy-preview", "PENDING"), status("license/cla", "SUCCESS")],
     "threads": [False]},
    {"repo": "acme/webapp", "number": 45, "title": "Drop the legacy login page", "state": "OPEN", "author": "dev", "updated": ago(minutes=5),
     "head": "0a0b0c0" + "4" * 33, "mergeable": "UNKNOWN", "mergeState": "UNKNOWN", "review": None, "checks": [], "threads": []},
    {"repo": "acme/api", "number": 7, "title": "Remove the v1 endpoints", "state": "MERGED", "author": "dev", "updated": ago(days=4, hours=1),
     "mergedAt": ago(days=4, hours=1), "closedAt": ago(days=4, hours=1), "head": "1a2b3c4" + "5" * 33,
     "mergeable": "CONFLICTING", "mergeState": "DIRTY", "review": "APPROVED",
     "checks": [run("build", "SUCCESS", ago(days=4, hours=2)), run("test", "SUCCESS", ago(days=4, hours=2))], "threads": [True]},
    {"repo": "acme/api", "number": 8, "title": "Try a new cache", "state": "CLOSED", "author": "other", "updated": ago(days=9),
     "closedAt": ago(days=9), "head": "2b3c4d5" + "6" * 33, "mergeable": "MERGEABLE", "mergeState": "UNKNOWN", "review": None,
     "checks": [], "threads": []},
    {"repo": "acme/api", "number": 9, "title": "Add rate limits to the public API", "state": "OPEN", "author": "dev", "updated": ago(hours=30),
     "head": "3c4d5e6" + "7" * 33, "mergeable": "MERGEABLE", "mergeState": "BLOCKED", "review": "REVIEW_REQUIRED",
     "checks": [run(n, "SUCCESS", ago(hours=31)) for n in ("build", "lint", "test")] + [run("deploy", "FAILURE", ago(hours=31)),
                run("docs", "SUCCESS", ago(hours=31))],
     "threads": [False, False]},
    {"repo": "acme/api", "number": 10, "title": "Split the monolith", "state": "CLOSED", "author": "other", "updated": ago(days=20),
     "closedAt": ago(days=20), "head": "4d5e6f7" + "8" * 33, "mergeable": "MERGEABLE", "mergeState": "UNKNOWN", "review": None,
     "checks": [run("job%02d" % n, "SUCCESS", ago(days=21)) for n in range(11)] + [run("job11", "FAILURE", ago(days=21))],
     "threads": [True] * 11 + [False]},
]
json.dump({"viewer": "dev", "prs": prs}, open(os.path.join(sys.argv[1], "db.json"), "w"))
PY
python3 -I "$T/db.py" "$FAKE" || { echo "could not write the PR database"; exit 1; }
calls() { if [ -e "$FAKE/calls.log" ]; then wc -l < "$FAKE/calls.log" | tr -d ' '; else echo 0; fi; }
fresh() { rm -f "$FAKE/calls.log" "$FAKE/search.log"; }

# (a) Codex hit its usage limit on HEAD: that is a failed review, not findings
use failed; run 42 -R acme/webapp --need codex
want='codex  ✗ review failed @56d1b7b (usage limit) · comment "@codex review" to retry'
check "failed review: status exits 0 and says the review failed, with the usage limit" '[ $rc -eq 0 ] && has "$want"'
check "failed review: no findings reported" '! has findings'
check "failed review: verdict PENDING, waiting on codex" 'has "verdict PENDING — waiting on: codex"'
run 42 -R acme/webapp --need codex --json
q='.codex.status == "failed" and .codex.on_head and (.codex.done | not) and .codex.findings == []
   and .codex.has_findings == null and .codex.unresolved == null and .codex.usage_limit
   and .codex.failed_at == "2026-10-20T10:03:19Z" and (.codex.retry_requested | not)'
check "failed review: --json says failed on HEAD, no finding flags, usage limit" 'json "$q"'
q='.verdict == "PENDING" and .waiting == ["codex"] and .blocking == [] and .fixes == [] and .stalled == []
   and .trigger_candidates == [{"bot": "codex", "body": "@codex review", "grace": 0, "why": "review failed on HEAD 56d1b7b (usage limit)"}]'
check "failed review: --json verdict PENDING, and codex is to be asked again at once" 'json "$q"'
run wait 42 -R acme/webapp --need codex --timeout 12s --interval 1
want='x codex review failed on HEAD 56d1b7b (usage limit); re-run with --trigger (or comment "@codex review")'
check "failed review: wait without --trigger exits 2 at once and says how to retry" '[ $rc -eq 2 ] && [ $took -lt 6 ] && has "$want"'

use failed-nolimit; run 42 -R acme/webapp --need codex
check "no usage-limit comment: failed, and the usage limit is not named" 'has "codex  ✗ review failed @56d1b7b · comment" && ! has "usage limit"'
use failed-stale-limit; run 42 -R acme/webapp --need codex
check "a usage-limit comment from before HEAD does not count" 'has "codex  ✗ review failed @56d1b7b · comment" && ! has "usage limit"'
use failed-older; run 42 -R acme/webapp --need codex
check "a failed review of an older commit: HEAD not reviewed, no findings" 'has "codex  ⧗ HEAD not reviewed — last review @3c1f9e2 failed" && ! has findings'

# (b) wait --trigger asks again once, then waits for the retry
use failed; run wait 42 -R acme/webapp --need codex --trigger --dry-run --timeout 2s --interval 1
want='dry-run: would comment "@codex review" on acme/webapp#42'
check "--trigger --dry-run: prints the @codex review it would post, posts nothing" 'has "$want" && [ "$(comments)" = 0 ]'
use failed; FAKE_THEN="failed-asked running clean" run wait 42 -R acme/webapp --need codex --trigger --timeout 12s --interval 1
check "--trigger: posts @codex review once, waits through the retry, exits 0 on CLEAN" \
  '[ $rc -eq 0 ] && [ "$(comments)" = 1 ] && grep -q -- "--body @codex review" "$FAKE/comments.log" && has "codex failed on HEAD, retry requested" && has "verdict CLEAN"'
use failed-asked; run 42 -R acme/webapp --need codex
check "a request after the failure: status says the retry is requested" 'has "codex  ✗ review failed @56d1b7b (usage limit) · retry requested"'
run wait 42 -R acme/webapp --need codex --trigger --timeout 2s --interval 1
check "a request after the failure counts as requested: no new comment, wait keeps waiting" \
  '[ $rc -eq 2 ] && [ "$(comments)" = 0 ] && has "x timed out after 2s: codex failed on HEAD, retry requested"'
use failed-nolimit; FAKE_THEN="late-limit running clean" run wait 42 -R acme/webapp --need codex --trigger --timeout 12s --interval 1
check "a usage-limit comment that lands after the retry is not a new failure" '[ $rc -eq 0 ] && [ "$(comments)" = 1 ] && has "verdict CLEAN"'
use failed-nolimit; FAKE_THEN="same-second running clean" run wait 42 -R acme/webapp --need codex --trigger --timeout 12s --interval 1
check "a retry in the same second as the failure counts as after it" '[ $rc -eq 0 ] && [ "$(comments)" = 1 ] && has "verdict CLEAN"'

# (c) Codex fails again after a request for HEAD: no point in waiting out the timeout
want='x codex review failed on HEAD 56d1b7b (usage limit) after "@codex review"; retry later: comment "@codex review" again'
use failed; FAKE_THEN="failed-asked failed-again" run wait 42 -R acme/webapp --need codex --trigger --timeout 12s --interval 1
check "failed again after the request: wait exits 2 at once, one comment posted" '[ $rc -eq 2 ] && [ $took -lt 6 ] && [ "$(comments)" = 1 ] && has "$want"'
use failed-again; run wait 42 -R acme/webapp --need codex --trigger --timeout 12s --interval 1
check "already failed after a request: wait --trigger posts nothing, exits 2 at once" '[ $rc -eq 2 ] && [ $took -lt 6 ] && [ "$(comments)" = 0 ] && has "$want"'
run wait 42 -R acme/webapp --need codex --timeout 12s --interval 1
check "already failed after a request: wait without --trigger exits 2 at once" '[ $rc -eq 2 ] && [ $took -lt 6 ] && has "$want"'
run 42 -R acme/webapp --need codex --json
q='.codex.status == "failed" and (.codex.retry_requested | not) and .trigger_candidates == [] and (.stalled | length) == 1 and .verdict == "PENDING"'
check "already failed after a request: --json lists codex as stalled" 'json "$q"'

# (d) regressions: completed and running reviews read as before
use clean; run 42 -R acme/webapp --need codex
check "completed clean: verdict CLEAN" 'has "codex  ✓ clean @56d1b7b · PR opened" && has "verdict CLEAN"'
run wait 42 -R acme/webapp --need codex --trigger --timeout 12s --interval 1
check "completed clean: wait exits 0 and posts nothing" '[ $rc -eq 0 ] && [ "$(comments)" = 0 ]'
use findings; run 42 -R acme/webapp --need codex
check "completed with findings: the finding and verdict FIX" \
  'has "codex  ✗ 1 finding(s) @56d1b7b (P2×1) · PR opened" && has "P2 src/auth/session.ts:51  Expire refresh tokens on logout" && has "verdict FIX — codex P2 src/auth/session.ts:51"'
run wait 42 -R acme/webapp --need codex --timeout 12s --interval 1
check "completed with findings: wait exits 1" '[ $rc -eq 1 ]'
use findings-unlisted; run 42 -R acme/webapp --need codex
check "completed with findings past the last 50 threads: still reported" 'has "codex  ✗ findings @56d1b7b, not among the last 50 threads"'
use running; run 42 -R acme/webapp --need codex
check "running on HEAD: shown as running" 'has "codex  … running @56d1b7b (HEAD)"'
run wait 42 -R acme/webapp --need codex --trigger --timeout 2s --interval 1
check "running on HEAD: wait keeps waiting, posts nothing, exits 2 at the timeout" '[ $rc -eq 2 ] && [ "$(comments)" = 0 ] && has "x timed out after 2s: codex running@56d1b7b"'
use pushed; run wait 42 -R acme/webapp --need sar --timeout 12s --interval 1
want='x sar has not started on HEAD 56d1b7b and will not without a trigger; re-run with --trigger (or comment "@architect-run")'
check "no SAR on a pushed HEAD: wait without --trigger exits 2 at once, as before" '[ $rc -eq 2 ] && [ $took -lt 6 ] && has "$want"'

# (e) Codex posts a review's findings in one plain PR comment instead of review threads
use comment-findings; run 42 -R acme/webapp --need codex
want='codex  ✗ 2 finding(s) @56d1b7b (P2×2) · in a comment: https://github.com/acme/webapp/pull/42#issuecomment-4'
check "findings in a plain comment: listed with the comment's link, verdict FIX" \
  'has "$want" && has "P2 src/auth/session.ts:64  Clear the session cookie on logout" && has "verdict FIX — codex P2 src/auth/session.ts:51; codex P2 src/auth/session.ts:64"'
run 42 -R acme/webapp --need codex --full
check "findings in a plain comment: --full shows each finding's text, not the footer" \
  'has "Logout leaves the refresh token valid." && has "The cookie outlives the session." && ! has "About Codex" && ! has "codex-code-review-finding"'
run wait 42 -R acme/webapp --need codex --trigger --timeout 12s --interval 1
check "findings in a plain comment: wait exits 1 and posts nothing" '[ $rc -eq 1 ] && [ "$(comments)" = 0 ]'
use comment-findings-p1; run 42 -R acme/webapp --need codex --json
q='.verdict == "BLOCK" and .blocking == ["codex P1 src/auth/session.ts:51"] and .fixes == ["codex P2 src/auth/session.ts:64"]
   and all(.codex.findings[]; .current and .open and .url == "https://github.com/acme/webapp/pull/42#issuecomment-4")'
check "a P1 in a plain comment, next to the summary's state: BLOCK" 'json "$q"'
use comment-unbadged; run 42 -R acme/webapp --need codex
check "a finding comment without a badge still counts, as P?" \
  'has "P? src/auth/session.ts:51  Codex finding comment" && has "verdict FIX — codex P? src/auth/session.ts:51"'
use comment-replied; run 42 -R acme/webapp --need codex
check "a reply does not clear a finding comment: verdict FIX" 'has "verdict FIX — codex P2 src/auth/session.ts:51; codex P2 src/auth/session.ts:64" && ! has "[replied]"'
use receipt; run 42 -R acme/webapp --need codex
check "a plain comment that found nothing: verdict CLEAN" 'has "codex  ✓ clean @56d1b7b" && has "verdict CLEAN"'
use comment-then-receipt; run 42 -R acme/webapp --need codex
check "a later no-findings comment on the same commit replaces the findings: CLEAN" 'has "codex  ✓ clean @56d1b7b" && ! has session.ts && has "verdict CLEAN"'
use comment-older-clean; run 42 -R acme/webapp --need codex
check "findings on an older commit, HEAD reviewed clean: verdict CLEAN" 'has "codex  ✓ clean @56d1b7b · PR opened" && ! has session.ts && has "verdict CLEAN"'
use comment-older-open; run 42 -R acme/webapp --need codex
want='codex  ✗ findings @56d1b7b, none posted for it · still open in an older comment: https://github.com/acme/webapp/pull/42#issuecomment-4'
check "findings on an older commit, HEAD's review flags findings but posts none: FIX" \
  'has "$want" && has "Expire refresh tokens on logout  (older @3c1f9e2)" && has "verdict FIX — codex P2 src/auth/session.ts:51; codex P2 src/auth/session.ts:64"'

# prland merges only on CLEAN from `prbots status --json`: a failed review must never pass
use failed; land 42 -R acme/webapp --need codex --dry-run
check "prland: a failed review does not pass the gate" '[ $rc -eq 1 ] && has "gate     PENDING" && ! has "would run" && [ ! -e "$FAKE/merge.log" ]'
use clean; land 42 -R acme/webapp --need codex --dry-run
check "prland: the same PR passes once Codex completes clean (control)" '[ $rc -eq 0 ] && has "gate     CLEAN" && has "would run: gh pr merge" && [ ! -e "$FAKE/merge.log" ]'
use comment-older-open; land 42 -R acme/webapp --need codex --dry-run
check "prland: findings left open in an older plain comment do not pass the gate" '[ $rc -eq 1 ] && has "gate     FIX" && ! has "would run" && [ ! -e "$FAKE/merge.log" ]'

# (f) status starts with one line of the PR's state; the rest of the digest is as before
use clean; run 42 -R acme/webapp --need codex
first=${out%%$'\n'*}
want='PR #42 · Fix session timeout · acme/webapp · OPEN · HEAD 56d1b7b · fix/session-timeout → main · can merge · approved'
check "header: number, title, state, head, branch and base, can merge, review decision" '[ "$first" = "$want" ]'
check "header: the digest after it is unchanged" 'has "codex  ✓ clean @56d1b7b · PR opened" && has "verdict CLEAN"'
run 42 -R acme/webapp --need codex --json
q='.title == "Fix session timeout" and .base == "main" and .author == "dev" and .mergeable == "MERGEABLE"
   and .merge_state == "CLEAN" and .review_decision == "APPROVED" and .merged_at == null and .verdict == "CLEAN"'
check "header: --json carries the same facts, and the verdict as before" 'json "$q"'
use hdr-draft; run 42 -R acme/webapp --need codex
check "header: a draft" 'has "· OPEN (draft) · HEAD 56d1b7b" && has "→ main · no conflicts · needs review"'
use hdr-merged; run 42 -R acme/webapp --need codex
check "header: merged, with the time, and no stale conflict" \
  'has "PR #42 · Fix session timeout · acme/webapp · MERGED 2026-10-21 14:02Z · HEAD 56d1b7b · fix/session-timeout → main · approved" && ! has conflicts'
use hdr-conflict; run 42 -R acme/webapp --need codex
check "header: a conflict and changes requested" 'has "→ main · conflicts · changes requested"'
use hdr-unknown; run 42 -R acme/webapp --need codex
check "header: mergeable unknown while GitHub computes it, and no review rule" \
  'has "→ main · mergeable unknown · no review rule" && has "ask again in a few seconds"'
check "header: a long title is cut to 60 characters with an ellipsis" 'has "PR #42 · Rework the session store so that refresh tokens expire on l… · acme/webapp"'
use clean; run 42 43 -R acme/webapp --need codex
check "status reads one PR: two is a usage error that points to list" '[ $rc -eq 3 ] && has "prbots list"'
run 42 -R acme/webapp --mine
check "status: list filters are a usage error" '[ $rc -eq 3 ] && has "are for prbots list"'

# (g) a failed read is an error, never "no checks"
use clean; FAKE_GH_FAIL=ratelimit run 42 -R acme/webapp --need codex,ci
check "status, rate limited: exit 3, says so, prints no digest" '[ $rc -eq 3 ] && has "rate limit" && ! has "no checks" && ! has verdict'
use clean; FAKE_GH_FAIL=ratelimit run 42 -R acme/webapp
check "status, rate limited while reading the workflows: exit 3, the SAR is not dropped quietly" '[ $rc -eq 3 ] && has "rate limit" && ! has verdict'
use clean; FAKE_WF_FAIL=502 run 42 -R acme/webapp
check "status: any failed read of the workflows is exit 3, not a gate without the SAR" '[ $rc -eq 3 ] && has "could not read acme/webapp'"'"'s workflows" && ! has verdict'
use clean; FAKE_WF_FAIL=403 FAKE_NO_ACTIONS=1 run 42 -R acme/webapp --json
check "status: a token that may not read Actions keeps the old default, codex and ci" '[ $rc -eq 0 ] && json ".need == [\"codex\", \"ci\"] and .verdict == \"CLEAN\""'
use clean; FAKE_NO_ACTIONS=1 run wait 42 -R acme/webapp --need codex,ci --timeout 5s --interval 1
check "wait: a token that may not read Actions still gets a verdict" '[ $rc -eq 0 ] && has "verdict CLEAN"'
use clean; FAKE_NO_ACTIONS=1 land 42 -R acme/webapp --need codex --dry-run
check "prland: a token that may not read Actions still passes the gate" '[ $rc -eq 0 ] && has "gate     CLEAN"'
FAKE_NO_ACTIONS=1 run list 42 -R acme/webapp
check "list: a token that may not read Actions is a failed read, with the reason" '[ $rc -eq 3 ] && has "Resource not accessible" && ! has "acme/webapp#42 "'
use clean; FAKE_GH_FAIL=network run wait 42 -R acme/webapp --need codex --timeout 5s --interval 1
check "wait, no answer from GitHub: exit 3 at once" '[ $rc -eq 3 ] && [ $took -lt 4 ] && has "GitHub read failed"'

# (h) prbots list: named PRs, in one call
fresh; run list 42 43 44 45 -R acme/webapp
check "list: four named PRs, one GraphQL call, exit 0" '[ $rc -eq 0 ] && [ "$(calls)" = 1 ] && [ "$(printf "%s\n" "$out" | wc -l | tr -d " ")" = 5 ]'
row() { printf '%s\n' "$out" | grep "^$1 " | tr -s ' '; }
check "list: an open PR that can merge; an older failed run of a check that passed later does not count" \
  '[ "$(row acme/webapp#42)" = "acme/webapp#42 open 56d1b7b ✓ 3 passed 2 unresolved approved can merge 3h ago Fix session timeout" ]'
check "list: a draft with failing checks: two names, how many more, the pending count; the long title cut" \
  '[ "$(row acme/webapp#43)" = "acme/webapp#43 draft a1b2c3d ✗ e2e, lint +1 more · 1 pending 0 unresolved needs review no conflicts, blocked 2d ago Add retries with backoff to the upload worker and…" ]'
check "list: a conflict with pending checks and a status context" \
  '[ "$(row acme/webapp#44)" = "acme/webapp#44 open 9f8e7d6 … 2/4 pending 1 unresolved changes requested conflicts 20m ago Bump the HTTP client" ]'
check "list: mergeable unknown, no checks, no review rule" \
  '[ "$(row acme/webapp#45)" = "acme/webapp#45 open 0a0b0c0 no checks 0 unresolved no review rule mergeable unknown 5m ago Drop the legacy login page" ]'
want='4 PRs · 3 open, 1 draft · checks: 1 passing, 1 failing, 1 pending, 1 without checks · 1 conflicting, 1 mergeable unknown · 3 unresolved threads'
check "list: the totals line" 'has "$want"'
run list 42 43 44 45 -R acme/webapp --json
q='(.prs | map(.number)) == [42, 43, 44, 45] and .missing == [] and .graphql_calls == 1 and .listing == null
   and (.prs[0] | .checks == {"total": 3, "passed": 3, "failing": [], "pending": [], "read": 4, "complete": true}
                  and .threads == {"total": 7, "unresolved": 2, "complete": true} and .head == "56d1b7b" + ("1" * 33))
   and (.prs[1] | .draft and .checks.failing == ["e2e", "lint", "unit"] and .checks.pending == ["build"])
   and (.prs[3] | .mergeable == "UNKNOWN" and .review_decision == null)
   and .totals.prs == 4 and .totals.conflicts == 1 and .totals.mergeable_unknown == 1 and .totals.unresolved_threads == 3'
check "list --json: rows, totals and the call count" 'json "$q"'

# two repos, a merged and a closed PR, in one call
fresh; run list https://github.com/acme/webapp/pull/42 https://github.com/acme/api/pull/7 https://github.com/acme/api/pull/8
check "list: PR URLs from two repos in one GraphQL call" '[ $rc -eq 0 ] && [ "$(calls)" = 1 ] && has "acme/webapp#42 " && has "acme/api#7 "'
check "list: merged and closed PRs show no merge state (GitHub's CONFLICTING is stale)" \
  '[ "$(row acme/api#7)" = "acme/api#7 merged 1a2b3c4 ✓ 2 passed 0 unresolved approved - 4d ago Remove the v1 endpoints" ] && row acme/api#8 | grep -q "^acme/api#8 closed 2b3c4d5 no checks .* - 9d ago Try a new cache$"'

# a PR or a repo that does not exist
run list 42 999 -R acme/webapp
check "list: a missing PR is named, the rest are printed, exit 1" \
  '[ $rc -eq 1 ] && has "acme/webapp#999  not found: no such pull request" && has "acme/webapp#42 " && has "1 PR · 1 open" && has "1 not found"'
run list https://github.com/acme/nothing/pull/1 https://github.com/acme/api/pull/7 --json
q='.missing == [{"repo": "acme/nothing", "number": 1, "why": "no such repository, or no access to it"}] and (.prs | map(.number)) == [7]'
check "list --json: a missing repo is in .missing, exit 1" '[ $rc -eq 1 ] && json "$q"'

# pages: 7 threads and 5 checks, 3 a page; a failing check and an unresolved thread on later pages
fresh; FAKE_PAGE=3 run list https://github.com/acme/webapp/pull/42 https://github.com/acme/api/pull/9 --json
q='(.prs[0] | .threads == {"total": 7, "unresolved": 2, "complete": true} and .checks.total == 3 and .checks.complete)
   and (.prs[1] | .checks.total == 5 and .checks.failing == ["deploy"] and .threads.unresolved == 2) and .graphql_calls == 3'
check "list: every page of threads and checks is read, in two more calls for both PRs" '[ $rc -eq 0 ] && [ "$(calls)" = 3 ] && json "$q"'
fresh; FAKE_PAGE=3 run list https://github.com/acme/api/pull/9
check "list: a failing check on the second page counts" '[ "$(calls)" = 2 ] && row acme/api#9 | grep -q "✗ deploy 2 unresolved"'
run list 44 -R acme/webapp --json
check "list: a queued rerun replaces the passing run before it: pending, not passed" \
  'json ".prs[0].checks | .total == 4 and .pending == [\"ci/deploy-preview\", \"test\"] and .passed == 2"'

# 10 rounds of pages, one item a page: the 12th thread and check are never read
fresh; FAKE_PAGE=1 run list https://github.com/acme/api/pull/10
check "list: past the last round, checks are not passed and threads are a minimum" \
  '[ $rc -eq 0 ] && [ "$(calls)" = 11 ] && row acme/api#10 | grep -q "? 11 read, none failing · more not read 0+ unresolved" && has "checks: 1 not all read · 0+ unresolved threads"'
FAKE_PAGE=1 run list https://github.com/acme/api/pull/10 --json
q='.prs[0] | .checks.complete == false and .checks.read == 11 and .threads == {"total": 12, "unresolved": 0, "complete": false}'
check "list --json: complete false on both" 'json "$q" && json ".totals.checks_passed == 0 and .totals.checks_partial == 1 and .totals.threads_partial == 1"'

# a page asked for that does not come, and a NOT_FOUND inside a PR's data, are failed reads
FAKE_PAGE=3 FAKE_DROP_PAGES=1 run list https://github.com/acme/api/pull/9
check "list: a next page that does not come: exit 3, no row" '[ $rc -eq 3 ] && has "no next page of checks for https://github.com/acme/api/pull/9" && ! has "acme/api#9 "'
FAKE_NESTED_NOT_FOUND=1 run list 42 43 -R acme/webapp
check "list: a NOT_FOUND inside a PR is not a missing PR: exit 3" '[ $rc -eq 3 ] && has "Could not resolve to a node" && ! has "no checks"'

# the rate limit and a lost answer are errors, never "no checks" or "closed"
FAKE_GH_FAIL=ratelimit run list 42 43 -R acme/webapp
check "list, rate limited: exit 3 and says so; no rows" '[ $rc -eq 3 ] && has "rate limit" && ! has "acme/webapp#42" && ! has "no checks" && ! has closed'
FAKE_GH_FAIL=network run list -R acme/webapp --json
check "list, no answer: exit 3, no JSON" '[ $rc -eq 3 ] && has "GitHub read failed" && ! has "\"prs\""'

# -R listings: GitHub search, one call for both repos, newest update first
fresh; run list -R acme/webapp -R acme/api
check "list -R: open PRs of both repos, newest update first, one call" \
  '[ $rc -eq 0 ] && [ "$(calls)" = 1 ] && [ "$(printf "%s\n" "$out" | cut -d" " -f1 | tr "\n" " ")" = "acme/webapp#45 acme/webapp#44 acme/webapp#42 acme/api#9 acme/webapp#43 5 " ]'
check "list -R: one search for both repos" 'grep -qx "repo:acme/api repo:acme/webapp is:pr is:open sort:updated-desc" "$FAKE/search.log"'
fresh; run list -R acme/webapp --mine --limit 2
check "list --mine --limit 2: two of your three, and says how many matched" \
  '[ $rc -eq 0 ] && has "acme/webapp#45 " && has "acme/webapp#44 " && ! has "acme/webapp#42 " && has "showing 2 of 3 matched, raise --limit"'
check "list --mine: searches author:@me" 'grep -q "author:@me" "$FAKE/search.log"'
run list -R acme/api --state merged
check "list --state merged" 'has "acme/api#7 " && ! has "acme/api#9 " && has "1 PR · 1 merged"'
run list -R acme/api --author nobody
check "list: nothing matches: 0 PRs and the search it ran" '[ $rc -eq 0 ] && has "0 PRs · searched: repo:acme/api is:pr is:open author:nobody sort:updated-desc"'
run list 7 -R acme/api -R acme/webapp
check "list: bare numbers with two -R repos is a usage error" '[ $rc -eq 3 ] && has "by URL"'
run list 7 -R acme/api --state merged
check "list: filters with only named PRs is a usage error" '[ $rc -eq 3 ] && has "shape a -R listing"'
run list -R acme/api --state bogus
check "list: a bad --state is a usage error" '[ $rc -eq 3 ]'
run list -R 'acme/api is:closed'
check "list: a repo that is not owner/repo is a usage error" '[ $rc -eq 3 ] && has "not owner/repo"'
run list 42 -R acme/webapp --need codex
check "list: a status or wait flag is a usage error, not ignored" '[ $rc -eq 3 ] && has "--need is for prbots status and wait"'

echo "$pass passed, $fail failed"
rm -rf "$T"
[ "$fail" -eq 0 ]
