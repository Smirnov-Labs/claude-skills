#!/usr/bin/env bash
# Sandbox test for skillsync: every path, HOME included, is redirected under a
# temp dir, so it never touches your real ~/.claude/skills, ~/.local/bin or the
# Codex and Antigravity skill folders.
#   tests/skillsync.sh                 test this checkout's bin/skillsync
#   TOOL=/path/to/skillsync tests/...  test another copy
set -uo pipefail
TOOL=${TOOL:-$(cd "$(dirname "$0")/.." && pwd)/bin/skillsync}
T=$(mktemp -d /tmp/skillsync-sandbox.XXXXXX)
mkdir -p "$T/home"; export HOME=$T/home
unset SKILLSYNC_CONFIG_DIR
# GIT_DIR, GIT_INDEX_FILE and the rest (set inside a git hook, say) would point the fixture commits at another repo,
# and an outside global config or template could run its hooks on them
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars) GIT_CONFIG_GLOBAL GIT_TEMPLATE_DIR
export GIT_CONFIG_NOSYSTEM=1
export SKILLSYNC_HOME=$T/src CLAUDE_SKILLS_DIR=$T/skills SKILLSYNC_BIN_DIR=$T/bin XDG_CONFIG_HOME=$T/cfg
export CODEX_SKILLS_DIR=$T/codex AGENTS_SKILLS_DIR=$T/agents GEMINI_SKILLS_DIR=$T/gemini
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
pass=0 fail=0
check() { if eval "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; echo "     output was: $out"; fi; }
mkskill() { mkdir -p "$1/skills/$2"; printf -- '---\nname: %s\n---\n' "$2" > "$1/skills/$2/SKILL.md"; }
commit() { git -C "$1" add -A && git -C "$1" commit -qm "$2"; }
run() { out=$("$TOOL" "$@" 2>&1); }

# upstream "public": alpha, beta (+ bin/betatool), repo-level bin/pubtool, a non-skill dir, a non-exec file
P=$T/up/public; mkdir -p "$P"; git -C "$P" init -q -b main
mkskill "$P" alpha; mkskill "$P" beta; mkdir -p "$P/skills/notaskill" "$P/skills/beta/bin" "$P/bin"
printf '#!/bin/sh\necho beta\n' > "$P/skills/beta/bin/betatool"; chmod +x "$P/skills/beta/bin/betatool"
printf '#!/bin/sh\n' > "$P/bin/pubtool"; chmod +x "$P/bin/pubtool"; echo x > "$P/bin/notes.txt"
printf '#!/bin/sh\n' > "$P/skills/beta/bin/ls"; chmod +x "$P/skills/beta/bin/ls"   # would shadow the real ls
commit "$P" init
# upstream "private": gamma (+ bin/foreigncmd) and a duplicate alpha
Q=$T/up/private; mkdir -p "$Q/skills/gamma/bin"; git -C "$Q" init -q -b main; mkskill "$Q" gamma; mkskill "$Q" alpha
printf '#!/bin/sh\n' > "$Q/skills/gamma/bin/foreigncmd"; chmod +x "$Q/skills/gamma/bin/foreigncmd"; commit "$Q" init

# pre-existing state that must be respected
mkdir -p "$T/skills" "$T/bin" "$T/elsewhere/alpha"
mkdir "$T/skills/handmade"                         # unmanaged real skill dir
ln -s "$T/elsewhere/alpha" "$T/skills/alpha"       # foreign symlink with a repo skill's name
ln -s /usr/bin/true "$T/bin/othertool"             # unrelated link in ~/.local/bin
ln -s /usr/bin/true "$T/bin/foreigncmd"            # someone else's link with a repo command's name
echo real > "$T/bin/pubtool"                        # real file colliding with a repo command

echo "== bootstrap: clone public, link"
git clone -q "$P" "$SKILLSYNC_HOME/public"; run link
check "alpha relinked from foreign link, and says so" '[ "$(readlink $T/skills/alpha)" = "$SKILLSYNC_HOME/public/skills/alpha" ] && echo "$out" | grep -q "relinking alpha"'
check "beta linked" '[ -L $T/skills/beta ]'
check "dir without SKILL.md ignored" '[ ! -e $T/skills/notaskill ]'
check "skill bin/ lands on PATH dir and runs" '[ "$($T/bin/betatool)" = beta ]'
check "real file in bin not replaced, warned" '[ "$(cat $T/bin/pubtool)" = real ] && echo "$out" | grep -q "pubtool is a real file"'
check "non-executable not linked" '[ ! -e $T/bin/notes.txt ]'
check "command that would shadow one on PATH not linked, warned" '[ ! -e $T/bin/ls ] && echo "$out" | grep -q "not linking ls, it would shadow"'
check "unmanaged dir and unrelated link untouched" '[ -d $T/skills/handmade ] && [ ! -L $T/skills/handmade ] && [ -L $T/bin/othertool ]'
rm -f "$T/bin/pubtool"; run link
check "repo command linked once the slot is free" '[ -L $T/bin/pubtool ]'
run link
check "idempotent: second run is quiet" '! echo "$out" | grep -qE "relinking|removed"'

echo "== add a second source (name derived from URL)"
run add "$Q"
check "cloned to SKILLSYNC_HOME/private" '[ -d $SKILLSYNC_HOME/private/.git ]'
check "gamma linked" '[ -L $T/skills/gamma ]'
check "someone else's link in bin not replaced, warned" '[ "$(readlink $T/bin/foreigncmd)" = /usr/bin/true ] && echo "$out" | grep -q "foreigncmd points at"'
check "duplicate alpha warned" 'echo "$out" | grep -q "alpha is provided twice"'
run add "$Q"
check "re-adding an existing source refuses" 'echo "$out" | grep -q "already exists"'

echo "== exclude list"
mkdir -p "$T/cfg/skillsync"; echo beta > "$T/cfg/skillsync/exclude"; run link
check "excluded skill unlinked, with its bin/" '[ ! -e $T/skills/beta ] && [ ! -e $T/bin/betatool ]'
rm -f "$T/cfg/skillsync/exclude"; run link
check "un-excluding restores it" '[ -L $T/skills/beta ] && [ -L $T/bin/betatool ]'

echo "== upstream change + sync (pull)"
git -C "$P" rm -rq skills/beta; mkskill "$P" epsilon; commit "$P" change
git -C "$Q" rm -rq skills/alpha; commit "$Q" dedupe
run
check "new upstream skill linked after pull" '[ -L $T/skills/epsilon ]'
check "deleted upstream skill and its command pruned" '[ ! -e $T/skills/beta ] && [ ! -L $T/skills/beta ] && [ ! -L $T/bin/betatool ]'

echo "== author checkout (symlinked source) + unreachable source"
D=$T/checkout; mkdir -p "$D"; git -C "$D" init -q -b main; mkskill "$D" zeta; commit "$D" init
git -C "$D" remote add origin "$T/does-not-exist"; ln -s "$D" "$SKILLSYNC_HOME/dev"
git -C "$SKILLSYNC_HOME/private" remote set-url origin "$T/also-missing"
run
check "checkout source linked" '[ -L $T/skills/zeta ]'
check "checkout source never pulled (no warning for it)" '! echo "$out" | grep -q "update dev"'
check "unreachable source warns, keeps local copy" 'echo "$out" | grep -q "could not update private" && [ -L $T/skills/gamma ]'
run -q
check "-q hides notices (unreachable source, link conflicts)" '[ -z "$out" ]'

echo "== list + removing a source"
run list
check "list shows checkout marker" 'echo "$out" | grep -q "^dev .*\[checkout"'
rm -rf "$SKILLSYNC_HOME/private"; run link
check "removing a source prunes its skills" '[ ! -L $T/skills/gamma ]'
check "other links survive" '[ -L $T/skills/alpha ] && [ -L $T/skills/zeta ] && [ -L $T/bin/othertool ] && [ "$(readlink $T/bin/foreigncmd)" = /usr/bin/true ]'

echo "== allow files for Codex and Antigravity"
mkskill "$D" orca-linear; mkskill "$D" orchestration      # names that other tools use for their own skills
mkdir -p "$T/agents/orca-linear"                          # a real skill folder that another tool installed
ln -s "$T/elsewhere/alpha" "$T/agents/orchestration"      # someone else's link
ln -s "$SKILLSYNC_HOME/public/skills/alpha" "$T/agents/alpha"   # an old skillsync link
run link
check "no allow file: Codex and Gemini folders not created" '[ ! -e $T/codex ] && [ ! -e $T/gemini ]'
check "no allow file: agents folder untouched, old skillsync link too" '[ "$(ls $T/agents | tr "\n" " ")" = "alpha orca-linear orchestration " ] && [ -L $T/agents/alpha ]'
printf '# Codex only\nepsilon\n\n' > "$T/cfg/skillsync/codex.allow"
printf 'zeta   # shared\n  alpha\norca-linear\norchestration\nnosuchskill\nzeta\n' > "$T/cfg/skillsync/agents.allow"
run link
check "Codex gets only its list" '[ "$(ls $T/codex)" = epsilon ] && [ "$(readlink $T/codex/epsilon)" = "$SKILLSYNC_HOME/public/skills/epsilon" ]'
check "agents gets only its list (comments, blanks, spaces ignored)" '[ "$(readlink $T/agents/zeta)" = "$SKILLSYNC_HOME/dev/skills/zeta" ] && [ "$(readlink $T/agents/alpha)" = "$SKILLSYNC_HOME/public/skills/alpha" ] && [ ! -e $T/agents/epsilon ]'
check "Gemini gets the agents list" '[ "$(ls $T/gemini | tr "\n" " ")" = "alpha orca-linear orchestration zeta " ]'
check "real folder and foreign link with allowed names left alone, and said" '[ -d $T/agents/orca-linear ] && [ ! -L $T/agents/orca-linear ] && [ "$(readlink $T/agents/orchestration)" = $T/elsewhere/alpha ] && echo "$out" | grep -q "orca-linear is a real file" && echo "$out" | grep -q "orchestration points at"'
check "unknown name warned once" '[ "$(echo "$out" | grep -c nosuchskill)" -eq 1 ]'
check "a name listed twice is not reported as a clash" '! echo "$out" | grep -q "provided twice"'
check "Claude still gets every skill" '[ -L $T/skills/alpha ] && [ -L $T/skills/epsilon ] && [ -L $T/skills/zeta ] && [ -L $T/skills/orca-linear ]'
run link
check "idempotent: second run relinks and removes nothing" '! echo "$out" | grep -qE "relinking|removed"'
run -q
check "-q shows only the unknown name" '[ "$(echo "$out" | grep -c .)" -eq 1 ] && echo "$out" | grep -q nosuchskill'
printf 'zeta\n' > "$T/cfg/skillsync/agents.allow"; run link
check "names dropped from the list: only skillsync links pruned" '[ ! -L $T/agents/alpha ] && [ ! -L $T/gemini/alpha ] && [ ! -L $T/gemini/orca-linear ] && [ -L $T/agents/zeta ] && [ -L $T/gemini/zeta ] && [ -d $T/agents/orca-linear ] && [ "$(readlink $T/agents/orchestration)" = $T/elsewhere/alpha ] && echo "$out" | grep -q "removed stale alpha from $T/agents"'
check "Claude keeps the dropped names" '[ -L $T/skills/alpha ] && [ -L $T/skills/orca-linear ]'
git -C "$P" rm -rq skills/epsilon; commit "$P" "drop epsilon"; run
check "skill gone from the sources: its Codex link pruned, the name warns" '[ -d $T/codex ] && [ ! -L $T/codex/epsilon ] && echo "$out" | grep -q "no skill named epsilon"'
echo zeta > "$T/cfg/skillsync/exclude"; run link
check "an excluded name is linked nowhere, and is not called unknown" '[ ! -L $T/agents/zeta ] && [ ! -L $T/gemini/zeta ] && [ ! -L $T/skills/zeta ] && ! echo "$out" | grep -q "no skill named zeta"'
rm -f "$T/cfg/skillsync/exclude"; run link
rm "$T/gemini/zeta"; ln -s "$SKILLSYNC_HOME/../elsewhere/alpha" "$T/gemini/zeta"   # starts with the source path, then leaves it
ln -s "$SKILLSYNC_HOME/../elsewhere/alpha" "$T/gemini/escape"
run link
check "a link that leaves the sources through .. is neither replaced nor pruned" '[ "$(readlink $T/gemini/zeta)" = "$SKILLSYNC_HOME/../elsewhere/alpha" ] && [ -L $T/gemini/escape ] && echo "$out" | grep -q "gemini/zeta points at"'
rm "$T/gemini/zeta" "$T/gemini/escape"; run link
ln -s "$T/skills" "$T/claude-alias"
out=$(AGENTS_SKILLS_DIR=$T/claude-alias "$TOOL" link 2>&1)
check "an agents folder that is the Claude folder is skipped; Claude keeps every skill" '[ -L $T/skills/alpha ] && [ -L $T/skills/orca-linear ] && [ -L $T/skills/zeta ] && echo "$out" | grep -q "claude-alias is the same folder"'
out=$(AGENTS_SKILLS_DIR=/$T/skills "$TOOL" link 2>&1)
check "the Claude folder spelled another way (//) is skipped too" '[ -L $T/skills/alpha ] && [ -L $T/skills/orca-linear ] && echo "$out" | grep -q "is the same folder"'
out=$(unset CODEX_SKILLS_DIR AGENTS_SKILLS_DIR GEMINI_SKILLS_DIR; "$TOOL" link 2>&1)
check "default folders are under HOME" '[ -d $HOME/.codex/skills ] && [ -L $HOME/.agents/skills/zeta ] && [ -L $HOME/.gemini/config/skills/zeta ]'
mkdir -p "$T/cfg2"; echo alpha > "$T/cfg2/codex.allow"
out=$(SKILLSYNC_CONFIG_DIR=$T/cfg2 "$TOOL" link 2>&1)
check "SKILLSYNC_CONFIG_DIR moves the allow files; no agents.allow there leaves agents alone" '[ -L $T/codex/alpha ] && [ -L $T/agents/zeta ] && [ -L $T/gemini/zeta ]'

echo; echo "passed $pass, failed $fail"; rm -rf "$T"; [ "$fail" -eq 0 ]
