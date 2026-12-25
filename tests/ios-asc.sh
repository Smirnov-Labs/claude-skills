#!/usr/bin/env bash
# Sandbox test for ios-asc: a local fake App Store Connect API (it answers 403 on the
# route Apple refuses team keys, as the real one does) and a throwaway P-256 key made
# with openssl. Nothing here reaches the network or reads a real key.
#   tests/ios-asc.sh                   test this checkout's script
#   TOOL=/path/to/ios-asc tests/...    test another copy
set -uo pipefail
TOOL=${TOOL:-$(cd "$(dirname "$0")/.." && pwd)/skills/ios-testflight-release/bin/ios-asc}
T=$(mktemp -d /tmp/ios-asc-test.XXXXXX)
pass=0 fail=0 SERVER=
cleanup() { [ -n "$SERVER" ] && kill "$SERVER" 2>/dev/null && wait "$SERVER" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
check() { if eval "$2"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; echo "     exit $rc, output: $out"; fi; }
run() { out=$(ASC_API_BASE="http://127.0.0.1:$PORT" "${PY[@]}" "$TOOL" "$@" 2>&1); rc=$?; }
hits() { grep -c -- "$1" "$T/requests.log"; }
state() { printf '%s' "$1" > "$T/state.json"; : > "$T/requests.log"; }

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$T/key.p8" 2>/dev/null
openssl pkey -in "$T/key.p8" -pubout -out "$T/pub.pem" 2>/dev/null
export ASC_KEY_ID=KEYID12345 ASC_ISSUER_ID=00000000-1111-2222-3333-444444444444 ASC_KEY_FILE=$T/key.p8 IOS_APP_ID=1234567890
unset IOS_SHIP_CONFIG IOS_GROUP IOS_BUNDLE_ID
PY=(python3)

cat > "$T/fake.py" <<'EOF'
import json, sys, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
STATE, LOG, TOKENS, PORT_FILE = sys.argv[1:5]

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, doc=None):
        raw = json.dumps(doc).encode() if doc is not None else b""
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
    def handle_any(self):
        url = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        with open(LOG, "a") as fh: fh.write(f"{self.command} {url.path} {url.query} {body}\n")
        with open(TOKENS, "a") as fh: fh.write(self.headers.get("Authorization", "") + "\n")
        st = json.load(open(STATE))
        if st.get("status"): return self.send(st["status"], {"errors": [{"code": "NOT_AUTHORIZED", "title": "no", "detail": "bad token"}]})
        p, m = url.path, self.command
        if m == "GET" and p == "/v1/apps":
            rows = [{"type": "apps", "id": a["id"]} for a in st.get("apps", []) if a["bundleId"] == q.get("filter[bundleId]")]
            return self.send(200, {"data": rows})
        if m == "GET" and p == "/v1/builds":
            if st.get("delay"):   # a slow answer: the client has given up by then, so change nothing
                time.sleep(st["delay"])
                try: return self.send(200, {"data": []})
                except OSError: return
            rows = [b for b in st["builds"] if b["app"] == q.get("filter[app]")]
            if "filter[preReleaseVersion.platform]" in q: rows = [b for b in rows if b.get("platform", "IOS") == q["filter[preReleaseVersion.platform]"]]
            if "filter[version]" in q: rows = [b for b in rows if b["build"] == q["filter[version]"]]
            if "filter[preReleaseVersion.version]" in q: rows = [b for b in rows if b["version"] == q["filter[preReleaseVersion.version]"]]
            if "filter[betaGroups]" in q:
                rows = [b for b in rows if b["id"] in st["members"].get(q["filter[betaGroups]"], []) and b["id"] == q.get("filter[id]")]
                return self.send(200, {"data": [{"type": "builds", "id": b["id"]} for b in rows]})
            rows.sort(key=lambda b: b["uploaded"], reverse=True)
            data, inc = [], []
            for b in rows[: int(q.get("limit", 50))]:
                states = b["processing"]
                now = states.pop(0) if len(states) > 1 else states[0]
                data.append({"type": "builds", "id": b["id"], "attributes": {"version": b["build"], "uploadedDate": b["uploaded"],
                             "processingState": now, "expired": False, "usesNonExemptEncryption": b.get("encryption")},
                             "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "pre-" + b["id"]}},
                                               "buildBetaDetail": {"data": {"type": "buildBetaDetails", "id": "bbd-" + b["id"]}}}})
                inc += [{"type": "preReleaseVersions", "id": "pre-" + b["id"], "attributes": {"version": b["version"]}},
                        {"type": "buildBetaDetails", "id": "bbd-" + b["id"], "attributes": {"internalBuildState": b.get("internal"), "externalBuildState": b.get("external")}}]
            json.dump(st, open(STATE, "w"))
            return self.send(200, {"data": data, "included": inc})
        parts = p.strip("/").split("/")
        if m == "GET" and len(parts) == 4 and parts[:2] == ["v1", "apps"] and parts[3] == "betaGroups":
            return self.send(200, {"data": [{"type": "betaGroups", "id": g["id"], "attributes": {"name": g["name"], "isInternalGroup": g["internal"]}} for g in st["groups"]]})
        if m == "GET" and len(parts) == 4 and parts[:2] == ["v1", "builds"] and parts[3] == "betaGroups":
            return self.send(403, {"errors": [{"code": "FORBIDDEN_ERROR", "title": "forbidden", "detail": "not allowed"}]})
        if m == "POST" and len(parts) == 5 and parts[:2] == ["v1", "betaGroups"] and parts[3:] == ["relationships", "builds"]:
            st["members"].setdefault(parts[2], []).extend(x["id"] for x in json.loads(body)["data"])
            json.dump(st, open(STATE, "w")); return self.send(204)
        if m == "GET" and len(parts) == 4 and parts[:2] == ["v1", "builds"] and parts[3] == "betaBuildLocalizations":
            return self.send(200, {"data": [{"type": "betaBuildLocalizations", "id": l["id"], "attributes": {"locale": l["locale"], "whatsNew": l["whatsNew"]}}
                                            for l in st.get("locs", []) if l["build"] == parts[2]]})
        if m in ("POST", "PATCH") and p.startswith("/v1/betaBuildLocalizations"):
            return self.send(201 if m == "POST" else 200, {"data": {}})
        if m == "POST" and p == "/v1/betaAppReviewSubmissions":
            return self.send(201, {"data": {}})
        return self.send(404, {"errors": [{"code": "NOT_FOUND", "title": "unknown route", "detail": p}]})
    do_GET = do_POST = do_PATCH = do_DELETE = handle_any

srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(PORT_FILE, "w").write(str(srv.server_address[1]))
srv.serve_forever()
EOF

cat > "$T/jwt.py" <<'EOF'
import base64, json, subprocess, sys
token, pub, tmp = sys.argv[1].split()[-1], sys.argv[2], sys.argv[3]
def unb64(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
head, body, sig = token.split(".")
h, b = json.loads(unb64(head)), json.loads(unb64(body))
assert h == {"alg": "ES256", "kid": "KEYID12345", "typ": "JWT"}, h
assert b["iss"] == "00000000-1111-2222-3333-444444444444" and b["aud"] == "appstoreconnect-v1", b
assert 0 < b["exp"] - b["iat"] <= 1200, b
raw = unb64(sig); assert len(raw) == 64
def der_int(x):
    v = x.lstrip(b"\0") or b"\0"
    return b"\x02" + bytes([len(v) + (v[0] >> 7)]) + (b"\0" if v[0] >> 7 else b"") + v
seq = der_int(raw[:32]) + der_int(raw[32:])
open(tmp + "/sig.der", "wb").write(b"\x30" + bytes([len(seq)]) + seq)
open(tmp + "/signed", "w").write(head + "." + body)
r = subprocess.run(["openssl", "dgst", "-sha256", "-verify", pub, "-signature", tmp + "/sig.der", tmp + "/signed"], capture_output=True, text=True)
sys.exit(0 if "Verified OK" in r.stdout else 1)
EOF

: > "$T/requests.log"
echo '{}' > "$T/state.json"
python3 "$T/fake.py" "$T/state.json" "$T/requests.log" "$T/tokens.log" "$T/port" & SERVER=$!
for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
PORT=$(cat "$T/port")

build() { # build ID BUILD VERSION UPLOADED STATES...: one build as JSON
  local id=$1 b=$2 v=$3 up=$4; shift 4
  local states; states=$(printf '"%s",' "$@"); states="[${states%,}]"
  printf '{"id":"%s","app":"1234567890","build":"%s","version":"%s","uploaded":"%s","processing":%s,"internal":"READY_FOR_BETA_TESTING","external":"READY_FOR_BETA_SUBMISSION","encryption":false}' "$id" "$b" "$v" "$up" "$states"
}
GRP='"groups":[{"id":"g-int","name":"Internal Testers","internal":true},{"id":"g-ext","name":"Public Beta","internal":false}]'

# ---- reading
state "{\"builds\":[$(build b41 41 1.2 2026-01-01T00:00:00Z VALID),$(build b42 42 1.2 2026-01-02T00:00:00Z VALID)],$GRP,\"members\":{}}"
run latest
check "latest prints the newest upload" '[ $rc -eq 0 ] && [[ $out == *"build: 1.2 (42)"* ]] && [[ $out == *"processing: VALID"* ]]'
check "the token is a valid ES256 JWT for the key (cryptography or pure Python)" 'python3 "$T/jwt.py" "$(tail -1 "$T/tokens.log")" "$T/pub.pem" "$T"'
PY=(python3 -S); run latest; PY=(python3)
check "without site packages (no cryptography) the pure-Python token verifies too" '[ $rc -eq 0 ] && python3 "$T/jwt.py" "$(tail -1 "$T/tokens.log")" "$T/pub.pem" "$T"'
run status --build 43 --version 1.2
check "status of a build App Store Connect lacks exits 1" '[ $rc -eq 1 ] && [[ $out == *"does not have 1.2 (43)"* ]]'
run status --build 42 --group "Internal Testers"
check "status reads group membership by filtering builds, never the 403 route" '[ $rc -eq 0 ] && [[ $out == *"in group Internal Testers: no"* ]] && [ "$(hits "GET /v1/builds/b42/betaGroups")" -eq 0 ]'

state "{\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z VALID),$(build m43 43 1.2 2026-01-03T00:00:00Z VALID | sed 's/}$/,"platform":"MAC_OS"}/')],$GRP,\"members\":{}}"
run status --build 43
check "a macOS build with the build number does not count as the iOS build" '[ $rc -eq 1 ]'
run latest
check "latest skips a newer macOS build" '[ $rc -eq 0 ] && [[ $out == *"build: 1.2 (42)"* ]]'

state "{\"apps\":[{\"id\":\"1234567890\",\"bundleId\":\"com.example.app\"}],\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z VALID)],$GRP,\"members\":{}}"
IOS_APP_ID='' run latest --bundle-id com.example.app
check "without an app ID it looks the app up by bundle ID" '[ $rc -eq 0 ] && [ "$(hits "GET /v1/apps filter%5BbundleId%5D=com.example.app")" -eq 1 ]'

# ---- settings: a flag beats the config file, which beats the environment
printf '# test\nexport ASC_KEY_ID="KEYID12345"  # quoted\nIOS_APP_ID = 999   # inline comment\n' > "$T/cfg.env"
run latest --config "$T/cfg.env"
check "the config file beats the environment" '[ "$(hits "filter%5Bapp%5D=999")" -ge 1 ]'
: > "$T/requests.log"
run latest --config "$T/cfg.env" --app-id 1234567890
check "a flag beats the config file" '[ "$(hits "filter%5Bapp%5D=999")" -eq 0 ] && [ "$(hits "filter%5Bapp%5D=1234567890")" -ge 1 ]'

# ---- waiting
state "{\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z PROCESSING PROCESSING VALID)],$GRP,\"members\":{}}"
run wait --build 42 --interval 0.2 --timeout 10
check "wait blocks until VALID in one call, printing each state once" '[ $rc -eq 0 ] && [ "$(grep -c ": PROCESSING" <<< "$out")" -eq 1 ] && [[ $out == *"1.2 (42): VALID"* ]] && [ "$(hits "GET /v1/builds ")" -eq 3 ]'
state "{\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z PROCESSING)],$GRP,\"members\":{}}"
run wait --build 42 --interval 0.2 --timeout 0.5
check "wait exits 5 at --timeout while Apple is still processing" '[ $rc -eq 5 ] && [[ $out == *"run the same command again"* ]]'
state "{\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z PROCESSING INVALID)],$GRP,\"members\":{}}"
run wait --build 42 --interval 0.2 --timeout 10
check "wait exits 4 when Apple marks the build INVALID" '[ $rc -eq 4 ]'
state "{\"delay\":6,\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z PROCESSING)],$GRP,\"members\":{}}"
started=$(date +%s); run wait --build 42 --interval 0.2 --timeout 2
# shellcheck disable=SC2034  # read inside the check below
took=$(( $(date +%s) - started ))
check "a slow API cannot hold wait past --timeout" '[ $rc -eq 5 ] && [ "$took" -le 4 ]'

# ---- finishing
state "{\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z PROCESSING VALID)],$GRP,\"members\":{}}"
printf 'Try the new export screen.\n' > "$T/notes.txt"
run finish --build 42 --group "Internal Testers" --what-to-test-file "$T/notes.txt" --interval 0.2 --timeout 10
check "finish adds the build through /v1/betaGroups/{id}/relationships/builds" '[ $rc -eq 0 ] && [ "$(hits "POST /v1/betaGroups/g-int/relationships/builds")" -eq 1 ] && [[ $out == *"in group Internal Testers: yes"* ]]'
check "finish never calls the build-side group routes" '[ "$(hits "/v1/builds/b42/betaGroups")" -eq 0 ] && [ "$(hits "/v1/builds/b42/relationships/betaGroups")" -eq 0 ]'
check "finish creates the What to Test text when the build has none" 'grep -q "POST /v1/betaBuildLocalizations .*Try the new export screen" "$T/requests.log"'
check "finish does not submit an internal build for Beta App Review" '[ "$(hits "betaAppReviewSubmissions")" -eq 0 ]'

state "{\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z VALID)],$GRP,\"members\":{\"g-int\":[\"b42\"]},\"locs\":[{\"id\":\"loc1\",\"build\":\"b42\",\"locale\":\"en-US\",\"whatsNew\":\"old\"}]}"
run finish --build 42 --group "Internal Testers" --what-to-test "Second pass" --interval 0.2
check "run again, finish adds nothing twice and updates the text in place" '[ $rc -eq 0 ] && [ "$(hits "POST /v1/betaGroups")" -eq 0 ] && grep -q "PATCH /v1/betaBuildLocalizations/loc1 .*Second pass" "$T/requests.log"'

state "{\"builds\":[$(build b42 42 1.2 2026-01-02T00:00:00Z VALID)],$GRP,\"members\":{}}"
run finish --build 42 --group "Public Beta" --what-to-test "x"
check "finish refuses an external group without --allow-external, before any write" '[ $rc -eq 2 ] && [[ $out == *"external group"* ]] && [ "$(grep -c -E "^(POST|PATCH)" "$T/requests.log")" -eq 0 ]'
run finish --build 42 --group "Public Beta" --what-to-test "x" --allow-external
check "with --allow-external it adds the build and submits it for Beta App Review" '[ $rc -eq 0 ] && [ "$(hits "POST /v1/betaGroups/g-ext/relationships/builds")" -eq 1 ] && [ "$(hits "POST /v1/betaAppReviewSubmissions")" -eq 1 ]'
run finish --build 42 --group "Nobody" --what-to-test "x"
check "an unknown group exits 2 and names the groups there are" '[ $rc -eq 2 ] && [[ $out == *"Internal Testers"* ]]'
run finish --build 42 --group "Internal Testers"
check "finish without What to Test is a usage error" '[ $rc -eq 2 ]'

# ---- failures
state '{"status":401}'
run latest
# shellcheck disable=SC2034  # read inside the check below
token=$(tail -1 "$T/tokens.log" | awk '{print $2}')
check "an API error exits 3 with Apple's error code" '[ $rc -eq 3 ] && [[ $out == *"HTTP 401"* ]] && [[ $out == *"NOT_AUTHORIZED"* ]]'
check "the output never holds the token" '[ -n "$token" ] && [[ $out != *"$token"* ]]'
ASC_KEY_FILE=$T/missing.p8 run latest
check "a missing key file exits 2" '[ $rc -eq 2 ] && [[ $out == *"cannot read the API key file"* ]]'
printf 'not a key\n' > "$T/bad.p8"
ASC_KEY_FILE=$T/bad.p8 run latest
check "a file that is not a P-256 key exits 2 without echoing it" '[ $rc -eq 2 ] && [[ $out != *"not a key"* ]]'
out=$(ASC_API_BASE=http://example.com python3 "$TOOL" latest 2>&1); rc=$?
check "a plain-http API base off this machine is refused" '[ $rc -eq 2 ] && [[ $out == *"must be an https URL"* ]]'

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
