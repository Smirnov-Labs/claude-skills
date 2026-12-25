#!/usr/bin/env bash
# Sandbox test for ios-ship: fake xcodebuild, xcrun (altool), sysctl, codesign,
# security, gh and ios-asc on PATH, real git repos in a temp dir. The fake altool
# leaves a `log stream` process behind in its folder, as the real one does, and the
# test starts an unrelated one that must survive. Nothing reaches Apple or GitHub.
#   tests/ios-ship.sh                   test this checkout's script
#   TOOL=/path/to/ios-ship tests/...    test another copy
set -uo pipefail
SRC=${TOOL:-$(cd "$(dirname "$0")/.." && pwd)/skills/ios-testflight-release/bin/ios-ship}
T=$(mktemp -d /tmp/ios-ship-test.XXXXXX)
pass=0 fail=0
cleanup() {
  for f in "$T"/*.pid; do
    [ -f "$f" ] && while read -r p; do kill "$p" 2>/dev/null; done < "$f"
  done
  rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
check() { if eval "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; echo "     exit $rc, output: $out"; fi; }
run() { : > "$FAKE_LOG"; out=$(cd "$T/repo" && "$TOOL" --config "$T/ship.env" "$@" 2>&1); rc=$?; }
logged() { grep -c -- "$1" "$FAKE_LOG"; }
scratch() { sed -n 's/^scratch: //p' <<< "$out"; }

for v in $(env | sed -n 's/^\(IOS_[A-Z_]*\|ASC_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export FAKE_LOG=$T/calls.log TMPDIR=$T/tmp FAKE_T=$T
mkdir -p "$T/bin" "$T/tool" "$T/tmp"
REAL_LSOF=$(command -v lsof) REAL_PS=$(command -v ps)
export REAL_LSOF REAL_PS
cp "$SRC" "$T/tool/ios-ship"; TOOL=$T/tool/ios-ship

# ---- fakes
cat > "$T/bin/xcodebuild" <<'EOF'
#!/usr/bin/env bash
args="$*"
case $args in
  *-showBuildSettings*) echo "settings $args" >> "$FAKE_LOG"; cat "$FAKE_T/settings.json"; exit 0 ;;
  *-exportArchive*)
    echo "export $args" >> "$FAKE_LOG"
    first=${PATH%%:*}
    echo "export-rsync $(readlink "$first/rsync")" >> "$FAKE_LOG"
    while [ $# -gt 0 ]; do case $1 in -exportPath) out=$2 ;; -exportOptionsPlist) opts=$2 ;; esac; shift; done
    cp "$opts" "$FAKE_T/used-export-options.plist"
    mkdir -p "$out"
    python3 -c 'import shutil, sys; shutil.make_archive(sys.argv[1], "zip", sys.argv[2])' "$out/Demo" "$FAKE_T/payload"
    mv "$out/Demo.zip" "$out/Demo.ipa" ;;
  *" archive"*)
    echo "archive $args" >> "$FAKE_LOG"
    echo "archive-pwd $PWD" >> "$FAKE_LOG"
    [ -e dirty.txt ] && echo "archive-saw-dirty" >> "$FAKE_LOG"
    [ -e prepared.txt ] && echo "archive-saw-prepared" >> "$FAKE_LOG"
    [ -e lib/sub.txt ] && echo "archive-saw-submodule" >> "$FAKE_LOG"
    [ -n "${FAKE_ARCHIVE_SLEEP:-}" ] && { echo $$ > "$FAKE_T/archive.pid"; exec sleep "$FAKE_ARCHIVE_SLEEP"; }
    [ "${FAKE_FAIL:-}" = archive ] && { echo "error: No signing certificate"; exit 65; }
    while [ $# -gt 0 ]; do case $1 in -archivePath) mkdir -p "$2" ;; esac; shift; done ;;
  *) echo "xcodebuild: unexpected $args" >&2; exit 64 ;;
esac
EOF
cat > "$T/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
[ "$1" = altool ] || { echo "xcrun: unexpected $*" >&2; exit 64; }
echo "altool $*" >> "$FAKE_LOG"
key=$(sed -n 's/.*--apiKey \([^ ]*\).*/\1/p' <<< "$*")
[ -e "private_keys/AuthKey_$key.p8" ] && echo "altool-found-key" >> "$FAKE_LOG"
case $* in *--upload-app*)
  # altool leaves this behind, in the folder it ran from
  "$FAKE_T/bin/log" stream --style compact --predicate altool < /dev/null > /dev/null 2>&1 &
  echo $! >> "$FAKE_T/orphans.pid"
  "$FAKE_T/bin/log" stream --predicate somebody-else < /dev/null > /dev/null 2>&1 &
  echo $! >> "$FAKE_T/bystanders.pid"
  [ "${FAKE_FAIL:-}" = upload ] && { echo "ERROR: upload failed, bearer token abc123"; exit 1; }
  echo "UPLOAD SUCCEEDED" ;;
esac
EOF
# A sleeper whose command line reads `log stream ...`, like the process altool leaves.
printf '#!/usr/bin/env python3\nimport time\ntime.sleep(300)\n' > "$T/bin/log"
# lsof and ps pass through, except that FAKE_GONE_PID plays a leftover that exits before the kill.
cat > "$T/bin/lsof" <<'EOF'
#!/usr/bin/env bash
[ -n "${FAKE_GONE_PID:-}" ] && { echo "$FAKE_GONE_PID"; exit 0; }
exec "$REAL_LSOF" "$@"
EOF
cat > "$T/bin/ps" <<'EOF'
#!/usr/bin/env bash
[ -n "${FAKE_GONE_PID:-}" ] && [ "$*" = "-o command= -p $FAKE_GONE_PID" ] && { echo "/usr/bin/log stream --predicate altool"; exit 0; }
exec "$REAL_PS" "$@"
EOF
cat > "$T/bin/sysctl" <<'EOF'
#!/usr/bin/env bash
case $* in *vm.loadavg*) echo "{ ${FAKE_LOAD:-1.50} 1.20 1.10 }" ;; *hw.ncpu*) echo 8 ;; esac
EOF
cat > "$T/bin/codesign" <<'EOF'
#!/usr/bin/env bash
case $1 in --verify) exit 0 ;; -dvv) echo "Authority=${FAKE_AUTHORITY:-Apple Distribution: Example Corp (ABCDE12345)}" >&2 ;; esac
EOF
cat > "$T/bin/security" <<'EOF'
#!/usr/bin/env bash
cat "$FAKE_T/profile.plist"
EOF
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%b\n' "${FAKE_CI:-completed\tsuccess}"
EOF
cat > "$T/tool/ios-asc" <<'EOF'
#!/usr/bin/env bash
echo "ios-asc $*" >> "$FAKE_LOG"
case $1 in
  status) exit "${FAKE_ASC_STATUS:-1}" ;;
  finish) while [ $# -gt 0 ]; do [ "$1" = --what-to-test-file ] && echo "notes: $(cat "$2")" >> "$FAKE_LOG"; shift; done
          exit "${FAKE_ASC_FINISH:-0}" ;;
esac
EOF
chmod +x "$T"/bin/* "$T"/tool/*
export PATH="$T/bin:$PATH"

cat > "$T/plist.py" <<'EOF'
import plistlib, sys
d = {}
for kv in sys.argv[2:]:
    k, v = kv.split("=", 1)
    keys = k.split(":")
    node = d
    for part in keys[:-1]:
        node = node.setdefault(part, {})
    node[keys[-1]] = {"true": True, "false": False, "[]": ["0000-device"]}.get(v, v)
plistlib.dump(d, open(sys.argv[1], "wb"))
EOF
plist() { python3 "$T/plist.py" "$@"; }
settings() { # settings APP_BUILD WIDGET_BUILD: the app, its widget and a framework the filter must skip
  printf '[{"target":"Demo","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.application","PRODUCT_BUNDLE_IDENTIFIER":"com.example.demo","MARKETING_VERSION":"1.2","CURRENT_PROJECT_VERSION":"%s"}},
{"target":"Widget","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.app-extension","PRODUCT_BUNDLE_IDENTIFIER":"com.example.demo.widget","MARKETING_VERSION":"1.2","CURRENT_PROJECT_VERSION":"%s"}},
{"target":"SomePod","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.framework","PRODUCT_BUNDLE_IDENTIFIER":"org.example.pod","MARKETING_VERSION":"7.0","CURRENT_PROJECT_VERSION":"1"}}]' "$1" "$2" > "$T/settings.json"
}
payload() { # payload [Info.plist overrides...]: the app inside the IPA
  rm -rf "$T/payload"; mkdir -p "$T/payload/Payload/Demo.app/PlugIns/Widget.appex"
  plist "$T/payload/Payload/Demo.app/Info.plist" CFBundleIdentifier=com.example.demo CFBundleShortVersionString=1.2 \
    CFBundleVersion=42 ITSAppUsesNonExemptEncryption=false "$@"
  plist "$T/payload/Payload/Demo.app/PlugIns/Widget.appex/Info.plist" CFBundleIdentifier=com.example.demo.widget CFBundleVersion="${WIDGET_BUILD:-42}"
  echo profile > "$T/payload/Payload/Demo.app/embedded.mobileprovision"
}
profile() { plist "$T/profile.plist" Name="iOS Team Store Provisioning Profile: com.example.demo" "$@"; }
reset_fakes() {
  settings 42 42; payload; profile Entitlements:beta-reports-active=true Entitlements:get-task-allow=false
  unset FAKE_LOAD FAKE_FAIL FAKE_AUTHORITY FAKE_CI FAKE_ASC_STATUS FAKE_ASC_FINISH WIDGET_BUILD
}

# ---- the app repo, pushed to a bare origin, with a submodule
git init -q --bare "$T/origin.git"
git init -q "$T/sub" && echo sub > "$T/sub/sub.txt" && git -C "$T/sub" add . && git -C "$T/sub" commit -qm sub
git clone -q "$T/origin.git" "$T/repo" 2>/dev/null
mkdir -p "$T/repo/Demo.xcodeproj" && echo '// project' > "$T/repo/Demo.xcodeproj/project.pbxproj"
git -C "$T/repo" -c protocol.file.allow=always submodule add -q "$T/sub" lib 2>/dev/null
git -C "$T/repo" add . && git -C "$T/repo" commit -qm app && git -C "$T/repo" push -q origin HEAD 2>/dev/null
echo key > "$T/AuthKey_KEYID12345.p8"
cat > "$T/ship.env" <<EOF
# the app
IOS_PROJECT=Demo.xcodeproj
IOS_SCHEME="Demo"   # quoted, with a comment
IOS_BUNDLE_ID=com.example.demo # the app
IOS_APP_ID=1234567890
export IOS_TEAM_ID=ABCDE12345
ASC_KEY_ID=KEYID12345
ASC_ISSUER_ID=00000000-1111-2222-3333-444444444444
ASC_KEY_FILE=$T/AuthKey_KEYID12345.p8
EOF
(cd "$T" && exec "$T/bin/log" stream --predicate somebody-else) < /dev/null > /dev/null 2>&1 &
echo $! > "$T/unrelated.pid"

# ---- the full run
reset_fakes
run
# shellcheck disable=SC2034  # read inside the checks below
work=$(scratch)
check "a clean pushed HEAD archives, checks and uploads" '[ $rc -eq 0 ] && [[ $out == *"uploaded com.example.demo 1.2 (42) from "* ]]'
check "cloud signing passes the API key to xcodebuild" '[ "$(grep "^archive " "$FAKE_LOG" | grep -c -- "-allowProvisioningUpdates -authenticationKeyPath $T/AuthKey_KEYID12345.p8 -authenticationKeyID KEYID12345 -authenticationKeyIssuerID 00000000-1111-2222-3333-444444444444 DEVELOPMENT_TEAM=ABCDE12345 CODE_SIGN_STYLE=Automatic")" -eq 1 ]'
check "the generated export options are app-store-connect for the team" 'grep -q "<string>app-store-connect</string>" "$T/used-export-options.plist" && grep -q "<string>ABCDE12345</string>" "$T/used-export-options.plist"'
check "the export runs with the system rsync first on PATH" '[ "$(logged "export-rsync /usr/bin/rsync")" -eq 1 ]'
check "the build runs in the snapshot, submodule included" '[ "$(logged "archive-pwd $work/src")" -eq 1 ] && [ "$(logged archive-saw-submodule)" -eq 1 ]'
check "altool validates, then uploads, and finds the key through ./private_keys" '[ "$(logged "altool altool --validate-app")" -eq 1 ] && [ "$(logged "altool altool --upload-app")" -eq 1 ] && [ "$(logged altool-found-key)" -eq 2 ]'
check "the log stream altool left behind is stopped" '! kill -0 "$(tail -1 "$T/orphans.pid")" 2>/dev/null && [[ $out == *"stopped the log stream altool left behind"* ]]'
check "an unrelated log stream keeps running" 'kill -0 "$(cat "$T/unrelated.pid")" 2>/dev/null'
check "a log stream in the scratch folder that is not altool's keeps running" 'kill -0 "$(tail -1 "$T/bystanders.pid")" 2>/dev/null'
check "the lock is released and the bulky build folders are gone" '[ ! -L "$T/tmp/ios-xcodebuild.lock" ] && [ ! -e "$work/src" ] && [ -f "$work/upload.log" ]'
check "with no What to Test it prints the ios-asc finish command, with this run's settings" '[[ $out == *"next: ios-asc finish --config $T/ship.env --app-id 1234567890 --key-file $T/AuthKey_KEYID12345.p8 --build 42 --version 1.2 --group"* ]] && [ "$(logged "ios-asc finish")" -eq 0 ]'
check "the API key is never copied into the scratch folder" '[ -L "$work/private_keys/AuthKey_KEYID12345.p8" ] && [ "$(grep -rl "^key$" "$work" | wc -l)" -eq 0 ]'

# ---- the repo gates
echo wip > "$T/repo/dirty.txt"
run --dry-run
check "a dirty tree is refused" '[ $rc -eq 2 ] && [[ $out == *"uncommitted changes"* ]] && [ "$(logged settings)" -eq 0 ]'
run --allow-dirty
check "--allow-dirty ships HEAD and keeps the dirty file out of the build" '[ $rc -eq 0 ] && [ "$(logged archive-saw-dirty)" -eq 0 ]'
rm "$T/repo/dirty.txt"
git -C "$T/repo" commit -q --allow-empty -m local
run --dry-run
check "a commit no remote branch has is refused" '[ $rc -eq 2 ] && [[ $out == *"no remote branch has"* ]]'
run --dry-run --allow-unpushed
check "--allow-unpushed lets it through" '[ $rc -eq 0 ]'
git -C "$T/repo" push -q origin HEAD 2>/dev/null
FAKE_CI='completed\tfailure' run --dry-run --ci-workflow ios.yml
check "--ci-workflow refuses a commit whose CI is red" '[ $rc -eq 2 ] && [[ $out == *"is not green"* ]]'

# ---- the Mac gates
FAKE_LOAD=40.0 run
check "a loaded Mac exits 3 and starts nothing" '[ $rc -eq 3 ] && [[ $out == *"load 40.0 is over 8"* ]] && [ "$(logged xcodebuild)" -eq 0 ] && [ -z "$(scratch)" ]'
FAKE_LOAD=40.0 run --max-load 50 --dry-run
check "--max-load raises the limit" '[ $rc -eq 0 ]'
# A process named xcodebuild for pgrep -x: sh keeps the script name, and stops its sleep on TERM.
mkdir -p "$T/busy" && printf '#!/bin/sh\nsleep 30 &\ntrap "kill $!; exit 0" TERM\nwait\n' > "$T/busy/xcodebuild" && chmod +x "$T/busy/xcodebuild"
"$T/busy/xcodebuild" & echo $! > "$T/busy.pid"
run --dry-run
check "a running xcodebuild exits 3" '[ $rc -eq 3 ] && [[ $out == *"another xcodebuild is running"* ]]'
run --dry-run --wait-busy 1
check "--wait-busy waits, then exits 3 if still busy" '[ $rc -eq 3 ] && [[ $out == *"waiting"* ]]'
kill "$(cat "$T/busy.pid")"; wait "$(cat "$T/busy.pid")" 2>/dev/null; rm "$T/busy.pid"
sleep 300 & echo $! > "$T/holder.pid"
ln -s "$(cat "$T/holder.pid")" "$T/tmp/ios-xcodebuild.lock"
run --dry-run
check "a lock held by a live process exits 3" '[ $rc -eq 3 ] && [[ $out == *"holds $T/tmp/ios-xcodebuild.lock"* ]]'
kill "$(cat "$T/holder.pid")"; wait "$(cat "$T/holder.pid")" 2>/dev/null; rm "$T/holder.pid"
run --dry-run
check "a lock left by a dead process is taken over" '[ $rc -eq 0 ] && [ ! -L "$T/tmp/ios-xcodebuild.lock" ]'

# ---- versions
settings 42 41; run --dry-run
check "targets that disagree on the build number are refused" '[ $rc -eq 2 ] && [[ $out == *"disagree"* ]]'
settings 42 42; run --dry-run --build 43
check "--build refuses a project with another build number" '[ $rc -eq 2 ] && [[ $out == *"asked for build 43"* ]]'
run --dry-run --bundle-id com.example.other
check "a scheme that builds another app is refused" '[ $rc -eq 2 ] && [[ $out == *"no app with bundle ID com.example.other"* ]]'
FAKE_ASC_STATUS=0 run --dry-run
check "a build App Store Connect already has is refused" '[ $rc -eq 2 ] && [[ $out == *"already has 1.2 (42)"* ]]'
run --dry-run --prepare 'touch prepared.txt'
check "--dry-run passes every check and builds nothing" '[ $rc -eq 0 ] && [[ $out == *"dry run: every check passed"* ]] && [ "$(logged "^archive ")" -eq 0 ] && [ "$(logged altool)" -eq 0 ]'
run --prepare 'touch prepared.txt'
check "--prepare runs in the snapshot before the build" '[ $rc -eq 0 ] && [ "$(logged archive-saw-prepared)" -eq 1 ] && [ ! -e "$T/repo/prepared.txt" ]'

# ---- signing
run --signing manual --dry-run
check "manual signing without export options is a usage error" '[ $rc -eq 2 ] && [[ $out == *"--export-options"* ]]'
plist "$T/manual.plist" method=app-store-connect signingStyle=manual
run --signing manual --export-options "$T/manual.plist"
check "manual signing uses the given export options and no API-key signing" '[ $rc -eq 0 ] && [ "$(grep -c -e "-allowProvisioningUpdates" -e DEVELOPMENT_TEAM "$FAKE_LOG")" -eq 0 ] && cmp -s "$T/manual.plist" "$T/used-export-options.plist"'

# ---- the IPA check
FAKE_AUTHORITY="Apple Development: Someone (ABCDE12345)" run
check "an IPA not signed for distribution is refused before upload" '[ $rc -eq 1 ] && [[ $out == *"not signed for distribution"* ]] && [ "$(logged altool)" -eq 0 ]'
profile Entitlements:beta-reports-active=true Entitlements:get-task-allow=true; run
check "a development profile (get-task-allow) is refused" '[ $rc -eq 1 ] && [[ $out == *"not an App Store build"* ]]'
reset_fakes; WIDGET_BUILD=41 payload; run
check "an extension with another build number is refused" '[ $rc -eq 1 ] && [[ $out == *"Widget.appex has build 41"* ]]'
reset_fakes; payload ITSAppUsesNonExemptEncryption=; python3 -c 'import plistlib, sys; p = sys.argv[1]; d = plistlib.load(open(p, "rb")); d.pop("ITSAppUsesNonExemptEncryption"); plistlib.dump(d, open(p, "wb"))' "$T/payload/Payload/Demo.app/Info.plist"; run
check "a missing ITSAppUsesNonExemptEncryption warns about export compliance" '[ $rc -eq 0 ] && [[ $out == *"export compliance"* ]]'

# ---- failures and finishing
reset_fakes; FAKE_FAIL=archive run
check "an archive failure exits 1 with the error lines" '[ $rc -eq 1 ] && [[ $out == *"No signing certificate"* ]] && [[ $out == *"archive failed"* ]]'
FAKE_FAIL=upload run
check "an upload failure exits 1, hides token lines and still stops the leftover" '[ $rc -eq 1 ] && [[ $out != *"abc123"* ]] && ! kill -0 "$(tail -1 "$T/orphans.pid")" 2>/dev/null'
reset_fakes
run --what-to-test "Try the new export screen" --group "Internal Testers"
check "--what-to-test runs ios-asc finish with the group and the text" '[ $rc -eq 0 ] && [ "$(logged "ios-asc finish .*--build 42 --version 1.2 --group Internal Testers")" -eq 1 ] && [ "$(logged "notes: Try the new export screen")" -eq 1 ]'
FAKE_ASC_FINISH=5 run --what-to-test "x" --group "Internal Testers"
check "when Apple is still processing it exits 5 with the command to run" '[ $rc -eq 5 ] && [[ $out == *"still processing it. Run: ios-asc finish --config $T/ship.env --app-id 1234567890"*"--group Internal\ Testers --what-to-test-file "* ]]'
# A PID that has exited. Never kill a job just forked: until it resets its traps, the
# child runs this script's TERM trap, and the EXIT trap then deletes $T.
true & gone=$!; wait "$gone"
FAKE_GONE_PID=$gone run
check "a leftover that exits before the kill does not stop the release" '[ $rc -eq 0 ] && [[ $out == *"uploaded com.example.demo"* ]] && [ ! -L "$T/tmp/ios-xcodebuild.lock" ]'
: > "$FAKE_LOG"
(cd "$T/repo" && FAKE_ARCHIVE_SLEEP=60 exec "$TOOL" --config "$T/ship.env") > "$T/term.out" 2>&1 &
tool=$!
for _ in $(seq 100); do [ -s "$T/archive.pid" ] && break; sleep 0.1; done
started=$(date +%s); kill -TERM "$tool"; wait "$tool"; rc=$?; out=$(cat "$T/term.out")
# shellcheck disable=SC2034  # read inside the check below
took=$(( $(date +%s) - started ))
check "a TERM during the archive stops xcodebuild at once and releases the lock" '[ $rc -eq 143 ] && [ "$took" -le 5 ] && ! kill -0 "$(cat "$T/archive.pid")" 2>/dev/null && [ ! -L "$T/tmp/ios-xcodebuild.lock" ]'
rm -f "$T/archive.pid"
run --what-to-test "x"
check "--what-to-test without a group is a usage error" '[ $rc -eq 2 ]'
out=$(cd "$T/repo" && "$TOOL" 2>&1); rc=$?
check "no settings at all is a usage error" '[ $rc -eq 2 ] && [[ $out == *"--scheme"* ]]'

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
