#!/usr/bin/env bash
# Sandbox test for ios-sim-verify: a fake `xcrun simctl` that logs each UDID it is
# handed, a fake xcodebuild and sysctl on PATH. The fake device list holds a shared
# simulator, a live run's simulator and a dead run's simulator: only the last may go.
#   tests/ios-sim-verify.sh                   test this checkout's script
#   TOOL=/path/to/ios-sim-verify tests/...    test another copy
set -uo pipefail
TOOL=${TOOL:-$(cd "$(dirname "$0")/.." && pwd)/skills/ios-simulator-verify/bin/ios-sim-verify}
T=$(mktemp -d /tmp/ios-sim-verify-test.XXXXXX)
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
run() { : > "$FAKE_LOG"; out=$(cd "$T/app" && "$TOOL" --project Demo.xcodeproj --scheme Demo --bundle-id com.example.demo \
  --screenshot-dir "$T/shots" --derived-data "$T/dd" --wait 0 "$@" 2>&1); rc=$?; }
logged() { grep -c -- "$1" "$FAKE_LOG"; }
line_of() { grep -n -m1 -- "$1" "$FAKE_LOG" | cut -d: -f1; }

for v in $(env | sed -n 's/^\(IOS_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
export FAKE_LOG=$T/calls.log FAKE_T=$T TMPDIR=$T/tmp XDG_CACHE_HOME=$T/cache
mkdir -p "$T/bin" "$T/tmp" "$T/app/Demo.xcodeproj"

sleep 300 & echo $! > "$T/alive.pid"
sleep 0 & dead=$!; wait "$dead"
cat > "$T/devices.json" <<EOF
{"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
  {"name": "iPhone 16", "udid": "SHARED-1", "state": "Booted"},
  {"name": "ios-sim-verify-$(cat "$T/alive.pid")", "udid": "LIVE-RUN-1", "state": "Booted"},
  {"name": "ios-sim-verify-$dead", "udid": "DEAD-RUN-1", "state": "Shutdown"},
  {"name": "ios-sim-verify-kept-$dead", "udid": "KEPT-1", "state": "Booted"}]}}
EOF
cat > "$T/runtimes.json" <<'EOF'
{"runtimes": [
  {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-17-5", "name": "iOS 17.5", "version": "17.5", "platform": "iOS", "isAvailable": true,
   "supportedDeviceTypes": [{"name": "iPhone 15", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-15", "productFamily": "iPhone"}]},
  {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-5", "name": "iOS 18.5", "version": "18.5", "platform": "iOS", "isAvailable": true,
   "supportedDeviceTypes": [{"name": "iPhone 15", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-15", "productFamily": "iPhone"},
                            {"name": "iPhone 16 Pro", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro", "productFamily": "iPhone"},
                            {"name": "iPad Pro 13-inch (M4)", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4", "productFamily": "iPad"}]},
  {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-19-0", "name": "iOS 19.0", "version": "19.0", "platform": "iOS", "isAvailable": false},
  {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-11-0", "name": "watchOS 11.0", "version": "11.0", "platform": "watchOS", "isAvailable": true}]}
EOF
echo '{"devicetypes": []}' > "$T/devicetypes.json"

cat > "$T/bin/xcrun" <<'EOF'
#!/usr/bin/env bash
[ "$1" = simctl ] || { echo "xcrun: unexpected $*" >&2; exit 64; }
shift
case $1 in
  list) cat "$FAKE_T/$3.json" ;;
  create) echo "create $2 $3 $4" >> "$FAKE_LOG"; echo NEW-SIM-1 ;;
  launch) shift; line="launch $1 $2"; shift 2; for a in "$@"; do line="$line [$a]"; done; echo "$line" >> "$FAKE_LOG"; echo "com.example.demo: 4242" ;;
  spawn) echo "spawn $2" >> "$FAKE_LOG"
         if [ ! -e "$FAKE_T/crash" ]; then printf '4242\t0\tUIKitApplication:com.example.demo[a1b2][rb-legacy]\n'
         elif [ -s "$FAKE_T/crash" ]; then printf -- '-\t11\tUIKitApplication:com.example.demo[a1b2][rb-legacy]\n'; fi ;;
  io) echo "io $2 $3 $4" >> "$FAKE_LOG"; echo PNG > "$4" ;;
  *) echo "$*" >> "$FAKE_LOG" ;;
esac
EOF
cat > "$T/bin/xcodebuild" <<'EOF'
#!/usr/bin/env bash
echo "xcodebuild $*" >> "$FAKE_LOG"
dd='' action="${*: -1}"
while [ $# -gt 0 ]; do [ "$1" = -derivedDataPath ] && dd=$2; shift; done
case $action in
  build|build-for-testing)
    [ -n "${FAKE_BUILD_SLEEP:-}" ] && { echo $$ > "$FAKE_T/build.pid"; exec sleep "$FAKE_BUILD_SLEEP"; }
    [ "${FAKE_FAIL:-}" = build ] && { echo "Demo.swift:3: error: cannot find 'x' in scope"; exit 65; }
    for app in Other:com.example.other Demo:com.example.demo; do
      mkdir -p "$dd/Build/Products/Debug-iphonesimulator/${app%%:*}.app"
      python3 -c 'import plistlib, sys; plistlib.dump({"CFBundleIdentifier": sys.argv[2]}, open(sys.argv[1], "wb"))' \
        "$dd/Build/Products/Debug-iphonesimulator/${app%%:*}.app/Info.plist" "${app#*:}"
    done ;;
  test-without-building)
    [ "${FAKE_FAIL:-}" = test ] && { echo "DemoTests.swift:9: error: XCTAssertEqual failed"; echo "** TEST FAILED **"; exit 65; }
    echo "Executed 3 tests, with 0 failures"; echo "** TEST SUCCEEDED **" ;;
esac
EOF
cat > "$T/bin/sysctl" <<'EOF'
#!/usr/bin/env bash
case $* in *vm.loadavg*) echo "{ ${FAKE_LOAD:-1.50} 1.20 1.10 }" ;; *hw.ncpu*) echo 8 ;; esac
EOF
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH"

# ---- the full run
run
check "a run builds, launches, screenshots and exits 0" '[ $rc -eq 0 ] && [ -f "$T/shots/light.png" ] && [[ $out == *"ok: com.example.demo ran on simulator NEW-SIM-1"* ]]'
check "it picks the newest available iOS runtime and its newest iPhone" '[ "$(logged "create ios-sim-verify-[0-9]* com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro com.apple.CoreSimulator.SimRuntime.iOS-18-5")" -eq 1 ]'
check "the steps run in order on the new simulator" '[ "$(line_of "create ")" -lt "$(line_of "bootstatus NEW-SIM-1 -b")" ] && [ "$(line_of "bootstatus")" -lt "$(line_of "xcodebuild")" ] && [ "$(line_of "xcodebuild")" -lt "$(line_of "install NEW-SIM-1")" ] && [ "$(line_of "install")" -lt "$(line_of "launch NEW-SIM-1")" ] && [ "$(line_of "launch")" -lt "$(line_of "io NEW-SIM-1 screenshot")" ]'
check "it builds for this simulator only, with its own build folder" '[ "$(logged "xcodebuild -project Demo.xcodeproj -scheme Demo -configuration Debug -destination id=NEW-SIM-1 -derivedDataPath $T/dd build")" -eq 1 ]'
check "it installs the app with the bundle ID, not another product" '[ "$(logged "install NEW-SIM-1 $T/dd/Build/Products/Debug-iphonesimulator/Demo.app")" -eq 1 ]'
check "on exit it shuts down and deletes the simulator it made" '[ "$(logged "shutdown NEW-SIM-1")" -eq 1 ] && [ "$(logged "delete NEW-SIM-1")" -eq 1 ] && [ "$(line_of "io NEW-SIM-1")" -lt "$(line_of "delete NEW-SIM-1")" ]'
check "it deletes a simulator a dead run left behind" '[ "$(logged "delete DEAD-RUN-1")" -eq 1 ]'
check "it never touches a shared, a live run's or a kept simulator" '[ "$(logged SHARED-1)" -eq 0 ] && [ "$(logged LIVE-RUN-1)" -eq 0 ] && [ "$(logged KEPT-1)" -eq 0 ] && [ "$(logged booted)" -eq 0 ]'
check "the lock is released" '[ ! -L "$T/tmp/ios-xcodebuild.lock" ]'

# ---- options
run --runtime 17.5 --device "iPhone 15"
check "--runtime and --device pick those" '[ $rc -eq 0 ] && [ "$(logged "create .* com.apple.CoreSimulator.SimDeviceType.iPhone-15 com.apple.CoreSimulator.SimRuntime.iOS-17-5")" -eq 1 ]'
run --device "iPhone 99"
check "an unknown device exits 2, names the choices and creates nothing" '[ $rc -eq 2 ] && [[ $out == *"iPhone 16 Pro"* ]] && [ "$(logged "create ")" -eq 0 ]'
run --runtime 19.0
check "a runtime that is not available exits 2" '[ $rc -eq 2 ] && [[ $out == *"no available iOS runtime"* ]]'
run --appearance both
check "--appearance both takes a light and a dark screenshot" '[ $rc -eq 0 ] && [ -f "$T/shots/light.png" ] && [ -f "$T/shots/dark.png" ] && [ "$(line_of "io NEW-SIM-1 screenshot $T/shots/light.png")" -lt "$(line_of "ui NEW-SIM-1 appearance dark")" ]'
run --appearance dark
check "--appearance dark sets dark before launch" '[ "$(line_of "ui NEW-SIM-1 appearance dark")" -lt "$(line_of "launch")" ] && [ -f "$T/shots/dark.png" ]'
run --content-size accessibility-extra-large
check "--content-size sets Dynamic Type before launch and names the file" '[ "$(line_of "ui NEW-SIM-1 content_size accessibility-extra-large")" -lt "$(line_of "launch")" ] && [ -f "$T/shots/light-accessibility-extra-large.png" ]'
run --launch-args '-UITest 1 -Name "Two words"'
check "--launch-args are split as a shell would split them" '[ "$(logged "launch NEW-SIM-1 com.example.demo \[-UITest\] \[1\] \[-Name\] \[Two words\]")" -eq 1 ]'
run --launch-args '-Name "unclosed'
check "an unmatched quote in --launch-args is a usage error" '[ $rc -eq 2 ] && [ "$(logged "create ")" -eq 0 ]'
run --keep-sim
check "--keep-sim leaves the simulator, renames it out of the sweep and prints how to delete it" '[ $rc -eq 0 ] && [ "$(logged "delete NEW-SIM-1")" -eq 0 ] && [ "$(logged "rename NEW-SIM-1 ios-sim-verify-kept-[0-9]")" -eq 1 ] && [[ $out == *"xcrun simctl delete NEW-SIM-1"* ]]'
run --test
check "--test builds for testing and runs the tests on this simulator, no clones" '[ $rc -eq 0 ] && [ "$(logged "build-for-testing")" -eq 1 ] && [ "$(logged "destination id=NEW-SIM-1 .*-parallel-testing-enabled NO .*test-without-building")" -eq 1 ]'

# ---- failures still delete the simulator
FAKE_FAIL='build' run
check "a build failure exits 1 with the error and deletes the simulator" '[ $rc -eq 1 ] && [[ $out == *"cannot find"* ]] && [ "$(logged "delete NEW-SIM-1")" -eq 1 ]'
FAKE_FAIL='test' run --test
check "a test failure exits 1 and deletes the simulator" '[ $rc -eq 1 ] && [[ $out == *"TEST FAILED"* ]] && [ "$(logged "delete NEW-SIM-1")" -eq 1 ] && [ "$(logged "launch")" -eq 0 ]'
touch "$T/crash"; run
check "an app that quits after launch exits 1 and deletes the simulator" '[ $rc -eq 1 ] && [[ $out == *"crashed or quit"* ]] && [ "$(logged "delete NEW-SIM-1")" -eq 1 ]'
echo dash > "$T/crash"; run
check "an app whose launchd row stays with no PID counts as quit" '[ $rc -eq 1 ] && [[ $out == *"crashed or quit"* ]]'
rm "$T/crash"
: > "$FAKE_LOG"
(cd "$T/app" && FAKE_BUILD_SLEEP=60 exec "$TOOL" --project Demo.xcodeproj --scheme Demo --bundle-id com.example.demo --derived-data "$T/dd") > "$T/term.out" 2>&1 &
tool=$!
for _ in $(seq 100); do [ -s "$T/build.pid" ] && break; sleep 0.1; done
started=$(date +%s); kill -TERM "$tool"; wait "$tool"; rc=$?; out=$(cat "$T/term.out")
# shellcheck disable=SC2034  # read inside the check below
took=$(( $(date +%s) - started ))
check "a TERM during the build stops it at once and deletes the simulator" '[ $rc -eq 143 ] && [ "$took" -le 5 ] && [ "$(logged "delete NEW-SIM-1")" -eq 1 ] && ! kill -0 "$(cat "$T/build.pid")" 2>/dev/null'

# ---- gates
FAKE_LOAD=40.0 run
check "a loaded Mac exits 3 before any simulator exists" '[ $rc -eq 3 ] && [ "$(logged "create ")" -eq 0 ]'
ln -s "$(cat "$T/alive.pid")" "$T/tmp/ios-xcodebuild.lock"
run
check "the lock ios-ship also takes makes it exit 3" '[ $rc -eq 3 ] && [[ $out == *"holds"* ]]'
rm "$T/tmp/ios-xcodebuild.lock"
out=$(cd "$T/app" && "$TOOL" --project Demo.xcodeproj 2>&1); rc=$?
check "no scheme is a usage error" '[ $rc -eq 2 ] && [[ $out == *"--scheme"* ]]'
printf 'IOS_PROJECT=Demo.xcodeproj  # the project\nIOS_SCHEME="Demo"\nIOS_BUNDLE_ID=com.example.demo\nIOS_CONFIGURATION=Release\n' > "$T/ship.env"
: > "$FAKE_LOG"; out=$(cd "$T/app" && "$TOOL" --config "$T/ship.env" --derived-data "$T/dd" --wait 0 2>&1); rc=$?
check "it reads the ios-ship config file but keeps Debug" '[ $rc -eq 0 ] && [ "$(logged "configuration Debug")" -eq 1 ]'

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
