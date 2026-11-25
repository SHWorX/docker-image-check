#!/usr/bin/env bash
#
# Integration test of the registry layer (Stage 4) against REAL curl.
#
# The unit tests use a mock curl, which cannot show whether the real curl
# accepts the generated configuration files or behaves as assumed. This script
# starts a throwaway HTTPS "registry" on 127.0.0.1 (self-signed certificate,
# Python standard library only) and drives the checker's registry functions
# against it with the real curl. It needs: bash, curl (7.58 or newer), openssl,
# python3. If the real jq is missing, the Python stand-in is used.
#
# Nothing leaves the machine. Usage: tests/integration_registry.sh

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$HERE/../docker-image-check.sh

for tool in curl openssl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "integration test: $tool is required" >&2; exit 2; }
done

TMP=$(mktemp -d)
SERVER_PID=""
cleanup() {
  [[ -z $SERVER_PID ]] || kill "$SERVER_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
mkdir -p "$TMP/bin" "$TMP/work" "$TMP/home"

if ! command -v jq >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nexec python3 "%s" "$@"\n' "$HERE/mocks/jq" >"$TMP/bin/jq"
  chmod +x "$TMP/bin/jq"
  echo "note: real jq not installed; using the Python stand-in"
fi
export PATH="$TMP/bin:$PATH"

# --- throwaway registry ----------------------------------------------------------

openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -days 1 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null ||
  { echo "integration test: cannot create a certificate" >&2; exit 2; }

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
SERVER_LOG=$TMP/server.log
: >"$SERVER_LOG"

cat >"$TMP/server.py" <<'PYEOF'
import hashlib, json, ssl, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, logfile, cert, key, factsfile = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
DIGEST = "sha256:" + "b" * 64
GOOD_BASIC = "Basic dGVzdHVzZXI6dGVzdHBhc3M="          # testuser:testpass
lock = threading.Lock()
state = {"flaky": 0}


def sha(b):
    return "sha256:" + hashlib.sha256(b).hexdigest()


CONFIG = {"amd64": "sha256:" + "2" * 64, "arm64": "sha256:" + "1" * 64}
MANIFEST = {k: json.dumps({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
                           "config": {"mediaType": "application/vnd.oci.image.config.v1+json", "digest": v, "size": 10},
                           "layers": []}).encode() for k, v in CONFIG.items()}
MANIFEST_DIGEST = {k: sha(v) for k, v in MANIFEST.items()}
INDEX = json.dumps({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [
    {"mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": MANIFEST_DIGEST["amd64"],
     "size": len(MANIFEST["amd64"]), "platform": {"os": "linux", "architecture": "amd64"}},
    {"mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": "sha256:" + "3" * 64, "size": 100,
     "annotations": {"vnd.docker.reference.type": "attestation-manifest"},
     "platform": {"os": "unknown", "architecture": "unknown"}},
    {"mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": MANIFEST_DIGEST["arm64"],
     "size": len(MANIFEST["arm64"]), "platform": {"os": "linux", "architecture": "arm64"}},
]}).encode()
BY_DIGEST = {MANIFEST_DIGEST[k]: MANIFEST[k] for k in MANIFEST}
BY_DIGEST[sha(INDEX)] = INDEX
with open(factsfile, "w") as f:
    f.write("INDEX_DIGEST=%s\nARM64_MANIFEST=%s\nAMD64_MANIFEST=%s\nARM64_CONFIG=%s\nAMD64_CONFIG=%s\n" % (
        sha(INDEX), MANIFEST_DIGEST["arm64"], MANIFEST_DIGEST["amd64"], CONFIG["arm64"], CONFIG["amd64"]))


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, headers=(), body=b""):
        self.send_response(code)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def challenge(self, host, repo):
        return [("WWW-Authenticate",
                 'Bearer realm="https://%s/token",service="test-registry",scope="repository:%s:pull"' % (host, repo))]

    def blob(self, body, digest=None):
        self.reply(200, [("Docker-Content-Digest", digest or sha(body)),
                         ("Content-Type", "application/vnd.oci.image.index.v1+json")], body)

    def ok(self):
        self.reply(200, [("Docker-Content-Digest", DIGEST),
                         ("Content-Type", "application/vnd.oci.image.index.v1+json")], b"{}")

    def route(self):
        host = self.headers.get("Host", "")
        auth = self.headers.get("Authorization", "")
        path = self.path.split("?")[0]
        with lock:
            with open(logfile, "a") as f:
                f.write(json.dumps({"method": self.command, "host": host, "path": self.path, "auth": auth}) + "\n")

        if path == "/token":
            tok = "GOODTOKEN" if auth == GOOD_BASIC else "ANONTOKEN"
            return self.reply(200, [("Content-Type", "application/json")],
                              json.dumps({"token": tok, "access_token": tok}).encode())
        if path == "/v2/team/app/manifests/v1":
            if auth in ("Bearer GOODTOKEN", "Bearer ANONTOKEN"):
                return self.ok()
            return self.reply(401, self.challenge(host, "team/app"))
        if path.startswith("/v2/team/multi/manifests/") or path.startswith("/v2/team/tampered/manifests/"):
            repo = path.split("/")[3]
            if auth not in ("Bearer GOODTOKEN", "Bearer ANONTOKEN"):
                return self.reply(401, self.challenge(host, "team/" + repo))
            ref = path.rsplit("/", 1)[1]
            if ref == "v1":
                return self.blob(INDEX)
            if repo == "tampered" and ref == MANIFEST_DIGEST["arm64"]:
                return self.blob(MANIFEST["amd64"], MANIFEST_DIGEST["arm64"])     # wrong content for that digest
            if ref in BY_DIGEST:
                return self.blob(BY_DIGEST[ref])
            return self.reply(404)
        if path == "/v2/team/private/manifests/v1":
            if auth == "Bearer GOODTOKEN":
                return self.ok()
            return self.reply(401, self.challenge(host, "team/private"))
        if path == "/v2/team/basic/manifests/v1":
            if auth == GOOD_BASIC:
                return self.ok()
            return self.reply(401, [("WWW-Authenticate", 'Basic realm="test"')])
        if path == "/v2/team/flaky/manifests/v1":
            with lock:
                state["flaky"] += 1
                n = state["flaky"]
            if n == 1:
                return self.reply(503, [("Retry-After", "0")])
            return self.ok()
        if path == "/v2/team/moved/manifests/v1":
            if host.startswith("localhost"):
                return self.reply(302, [("Location", "https://127.0.0.1:%d/v2/team/moved/manifests/v1" % port)])
            if auth in ("Bearer GOODTOKEN", "Bearer ANONTOKEN"):
                return self.ok()
            return self.reply(401, self.challenge(host, "team/moved"))
        if path == "/v2/team/echo/manifests/v1":
            return self.reply(302, [("Location", "https://127.0.0.1:%d/v2/team/seen/manifests/v1" % port)])
        if path == "/v2/team/seen/manifests/v1":
            return self.ok()
        if path == "/v2/team/slow/manifests/v1":
            if auth in ("Bearer GOODTOKEN", "Bearer ANONTOKEN"):
                time.sleep(4)
                return self.ok()
            return self.reply(401, self.challenge(host, "team/slow"))
        return self.reply(404)

    do_GET = route
    do_HEAD = route


srv = ThreadingHTTPServer(("127.0.0.1", port), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("ready", flush=True)
srv.serve_forever()
PYEOF

python3 "$TMP/server.py" "$PORT" "$SERVER_LOG" "$TMP/cert.pem" "$TMP/key.pem" "$TMP/facts.txt" >"$TMP/server.out" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do grep -q ready "$TMP/server.out" 2>/dev/null && break; sleep 0.1; done
grep -q ready "$TMP/server.out" || { echo "integration test: server did not start"; cat "$TMP/server.out"; exit 2; }

# --- harness ---------------------------------------------------------------------------

HOST=localhost:$PORT
PASS=0
FAIL=0
GOOD_B64=$(printf 'testuser:testpass' | base64 -w0)

ok()   { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
FAILED_NAMES=()
bad()  { FAILED_NAMES+=("$1"); FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n     last server requests:\n' "$1" "$2"; tail -n 6 "$SERVER_LOG" | sed 's/^/       /'; }
check() { # check NAME CONDITION_EXIT_STATUS [DETAIL]
  if (( $2 == 0 )); then ok "$1"; else bad "$1" "${3:-}"; fi
}
server_log_reset() { : >"$SERVER_LOG"; }
served() { grep -c -F -- "$1" "$SERVER_LOG"; }

# run CODE: execute CODE in a fresh shell that has sourced the checker.
run() {
  (
    unset DOCKER_CONFIG
    export HOME=$TMP/home LC_ALL=C TMPDIR=$TMP/work DOCKER_IMAGE_CHECK_RETRY_BASE=0
    [[ ${NO_CA:-} == 1 ]] || export CURL_CA_BUNDLE=$TMP/cert.pem
    # shellcheck disable=SC1090
    source "$SCRIPT"
    REGISTRY_TIMEOUT=10
    REGISTRY_RETRIES=2
    create_workdir
    prepare_registry_auth
    eval "$1"
  ) 2>&1
}

req() { # req REPO  (HEAD of /v2/REPO/manifests/v1 on the test registry)
  printf 'if registry_request %s %s %s HEAD /v2/%s/manifests/v1 "$MANIFEST_ACCEPT"; then printf "RESULT:ok|%%s|%%s\\n" "$HTTP_STATUS" "${RESP_HDR[docker-content-digest]:-}"; else printf "RESULT:err|%%s\\n" "$LAST_ERROR"; fi' \
    "$HOST" "$HOST" "$1" "$1"
}
result() { grep -o 'RESULT:.*' <<<"$1" | head -1 | sed 's/^RESULT://'; }

set_docker_config() { mkdir -p "$TMP/home/.docker"; printf '%s\n' "$1" >"$TMP/home/.docker/config.json"; chmod 600 "$TMP/home/.docker/config.json"; }
clear_docker_config() { rm -rf "$TMP/home/.docker"; }

DIGEST=sha256:$(printf 'b%.0s' {1..64})

echo "real curl: $(curl --version | head -1 | cut -d' ' -f1-2); registry on $HOST"

# 1. anonymous bearer flow
clear_docker_config; server_log_reset
out=$(run "$(req team/app)")
[[ $(result "$out") == "ok|200|$DIGEST" ]]; check "anonymous bearer flow works with real curl" $? "$out"
[[ $(served '"auth": "Bearer ANONTOKEN"') -ge 1 ]]; check "the anonymous token was used" $?

# 2. credentials: token request carries Basic credentials and yields the privileged token
set_docker_config "{\"auths\":{\"$HOST\":{\"auth\":\"$GOOD_B64\"}}}"; server_log_reset
out=$(run "$(req team/private)")
[[ $(result "$out") == "ok|200|$DIGEST" ]]; check "credentials give access to a private repository" $? "$out"
[[ $(served "\"auth\": \"Basic $GOOD_B64\"") -eq 1 ]]; check "basic credentials were sent to the token endpoint once" $?

clear_docker_config; server_log_reset
out=$(run "$(req team/private)")
[[ $(result "$out") == err*"rejected the credentials"* ]]; check "private repository without credentials fails cleanly" $? "$out"
[[ $(served '/v2/team/private/manifests/v1') -le 3 ]]; check "no request loop on rejection" $?

# 3. basic challenge
set_docker_config "{\"auths\":{\"$HOST\":{\"auth\":\"$GOOD_B64\"}}}"
out=$(run "$(req team/basic)")
[[ $(result "$out") == "ok|200|$DIGEST" ]]; check "basic authentication challenge is answered" $? "$out"
clear_docker_config
out=$(run "$(req team/basic)")
[[ $(result "$out") == "err|registry $HOST requires authentication and no credentials are configured" ]]; check "basic challenge without credentials fails cleanly" $? "$out"

# 4. retry after HTTP 503
clear_docker_config; server_log_reset
out=$(run "$(req team/flaky)")
[[ $(result "$out") == "ok|200|$DIGEST" && $(served '/v2/team/flaky/manifests/v1') -eq 2 ]]; check "HTTP 503 is retried and then succeeds" $? "$out"

# 5. cross-host redirect: continue against the final host; the realm is on that host
set_docker_config "{\"auths\":{\"$HOST\":{\"auth\":\"$GOOD_B64\"}}}"; server_log_reset
out=$(run "$(req team/moved); $(req team/moved)")
[[ $(grep -o 'RESULT:ok|200|' <<<"$out" | wc -l) -eq 2 ]]; check "redirect to another host is followed (twice)" $? "$out"
[[ $(served '"host": "127.0.0.1:') -ge 3 ]]; check "later requests go straight to the redirect target" $?
if grep -F "Basic $GOOD_B64" "$SERVER_LOG" | grep -q '127.0.0.1'; then r=1; else r=0; fi
check "credentials for localhost were not sent to 127.0.0.1" $r

# 6. curl really drops Authorization across hosts (the premise of the redirect handling)
clear_docker_config; server_log_reset
run 'http_request GET "https://'"$HOST"'/v2/team/echo/manifests/v1" x "Bearer SECRETBEARER"; echo "status=$HTTP_STATUS"' >/dev/null
[[ $(served '"host": "localhost:'"$PORT"'", "path": "/v2/team/echo/manifests/v1", "auth": "Bearer SECRETBEARER"') -eq 1 ]]; check "first hop carried the Authorization header" $?
[[ $(served '"host": "127.0.0.1:'"$PORT"'", "path": "/v2/team/seen/manifests/v1", "auth": ""') -eq 1 ]]; check "cross-host redirect dropped the Authorization header" $?

# 7. TLS verification is never disabled
server_log_reset
out=$(NO_CA=1 run "$(req team/app)")
[[ $(result "$out") == err*"curl exit status 60"* ]]; check "untrusted certificate is rejected (curl exit status 60)" $? "$out"
[[ $(served '/v2/team/app') -eq 0 ]]; check "no request reached the server without a trusted certificate" $?
if grep -n -i -E 'insecure|--proxy-insecure|ssl-no-revoke|CURLOPT_SSL_VERIFY' "$SCRIPT" | grep -v '^\s*#' | grep -q -i 'insecure'; then r=1; else r=0; fi
check "the script never writes an 'insecure' option" $r

# 8. nothing sensitive in the process list while a request is in flight
set_docker_config "{\"auths\":{\"$HOST\":{\"auth\":\"$GOOD_B64\"}}}"; server_log_reset
( run "$(req team/slow)" >"$TMP/slow.out" ) &
slow_pid=$!
seen=0; leak=""
# Poll for as long as the request is actually running (not for a fixed window).
while kill -0 "$slow_pid" 2>/dev/null; do
  while IFS= read -r line; do
    [[ $line == *"curl -q -K"* ]] || continue
    seen=$((seen + 1))
    for needle in testuser testpass "$GOOD_B64" GOODTOKEN ANONTOKEN "$HOST" 127.0.0.1 /v2/ token; do
      [[ $line != *"$needle"* ]] || leak="$needle in: $line"
    done
  done < <(ps -eo args 2>/dev/null)
  sleep 0.05
done
wait "$slow_pid"
[[ $seen -gt 0 ]]; check "a curl process was observed while the request was running" $? "no curl process seen"
[[ -z $leak ]]; check "process list shows only 'curl -q -K <file>': no URL, host, token or credential" $? "$leak"
[[ $(result "$(<"$TMP/slow.out")") == "ok|200|$DIGEST" ]]; check "the slow request still succeeded" $? "$(<"$TMP/slow.out")"

# 9. working-directory hygiene
out=$(run "$(req team/app); ls \"\$WORKDIR\" | grep -c '\\.cfg' || true")
[[ $out == *$'\n0' || $out == 0 ]]; check "no curl configuration file is left in the work directory" $? "$out"

# 11. manifest resolution with real curl, real hashing, an index with attestations
# shellcheck disable=SC1090
source "$TMP/facts.txt"
clear_docker_config
probe() { HOME=$TMP/home TMPDIR=$TMP/work CURL_CA_BUNDLE=$TMP/cert.pem DOCKER_IMAGE_CHECK_RETRY_BASE=0 bash "$HERE/registry_probe.sh" "$@" 2>&1; }
out=$(probe --platform linux/arm64/v8 "$HOST/team/multi:v1")
[[ $out == *"Digest:     $INDEX_DIGEST"* && $out == *"Manifest:   index (3 entries)"* && \
   $out == *"Platform manifest digest: $ARM64_MANIFEST"* && $out == *"Config digest:            $ARM64_CONFIG"* ]]
check "arm64/v8 resolves to the arm64 image through the index (attestation entry ignored)" $? "$out"
out=$(probe --platform linux/amd64 "$HOST/team/multi:v1")
[[ $out == *"Platform manifest digest: $AMD64_MANIFEST"* && $out == *"Config digest:            $AMD64_CONFIG"* ]]
check "amd64 resolves to the amd64 image" $? "$out"
out=$(probe --platform linux/riscv64 "$HOST/team/multi:v1"); rc=$?
[[ $rc -eq 1 && $out == *"the registry has no image for platform linux/riscv64"* ]]
check "an unavailable platform fails clearly" $? "rc=$rc $out"
out=$(probe --platform linux/arm64 "$HOST/team/tampered:v1"); rc=$?
[[ $rc -eq 1 && $out == *"does not match that digest"* ]]
check "a manifest whose content does not match its digest is rejected" $? "rc=$rc $out"
out=$(probe --platform linux/arm64/v8 "$HOST/team/multi@$INDEX_DIGEST")
[[ $out == *"Digest:     $INDEX_DIGEST"* && $out == *"Platform manifest digest: $ARM64_MANIFEST"* ]]
check "the probe resolves a digest-pinned reference (a previously pulled image can be inspected)" $? "$out"
out=$(probe "$HOST/team/multi@sha256:$(printf 'e%.0s' {1..64})"); rc=$?
[[ $rc -eq 1 && $out == *"FAILED"*"404"* ]]
check "an unknown digest fails clearly" $? "rc=$rc $out"
out=$(probe "$HOST/team/multi:v1")
[[ $out == *"Bearer token: obtained from $HOST"* ]]
check "the probe names the token endpoint host" $? "$out"

# 12. comparison decisions against the real (local) registry
clear_docker_config
OLD_DIGEST=sha256:$(printf 'f%.0s' {1..64})
compare_case() {   # compare_case STORE REPO_DIGESTS LABEL IMAGE_ID -> "STATUS|BASIS"
  local out
  out=$(run "
    parse_image_reference '$HOST/team/multi:v1' || exit 9
    id=c1
    C_NAME[\$id]=c1; C_NORM_REF[\$id]=\$REF_CANON; C_API_HOST[\$id]=\$REF_API_HOST; C_REGISTRY[\$id]=\$REF_REGISTRY
    C_REPOSITORY[\$id]=\$REF_REPOSITORY; C_TAG[\$id]=\$REF_TAG; C_OS[\$id]=linux; C_ARCH[\$id]=arm64; C_VARIANT[\$id]=v8
    C_REPO_DIGESTS[\$id]='$2'; C_COMPOSE_IMAGE[\$id]='$3'; C_IMAGE_ID[\$id]='$4'; IMAGE_STORE='$1'
    RES_STATUS[\$id]=PENDING
    if resolve_top_digest \$id; then compare_container \$id; else RES_STATUS[\$id]=CHECK_FAILED; RES_BASIS[\$id]=none; fi
    printf 'RESULT:%s|%s\n' \"\${RES_STATUS[\$id]}\" \"\${RES_BASIS[\$id]}\"")
  result "$out"
}
[[ $(compare_case containerd "$HOST/team/multi@$INDEX_DIGEST" "" "$OLD_DIGEST") == "UP_TO_DATE|digest" ]]
check "comparison: matching registry digest is up to date (containerd)" $?
[[ $(compare_case classic "$HOST/team/multi@$INDEX_DIGEST" "" "$OLD_DIGEST") == "UP_TO_DATE|digest" ]]
check "comparison: matching registry digest is up to date (classic)" $?
[[ $(compare_case containerd "$HOST/team/multi@$OLD_DIGEST" "$ARM64_MANIFEST" "$OLD_DIGEST") == "UP_TO_DATE|platform" ]]
check "comparison: Compose label equal to the registry's platform manifest confirms the image" $?
[[ $(compare_case containerd "$HOST/team/multi@$OLD_DIGEST" "$OLD_DIGEST" "$OLD_DIGEST") == "UPDATE_AVAILABLE|platform" ]]
check "comparison: a different Compose label means an update" $?
[[ $(compare_case containerd "$HOST/team/multi@$OLD_DIGEST" "" "$OLD_DIGEST") == "UPDATE_AVAILABLE|index" ]]
check "comparison: no label means a coarse update" $?
[[ $(compare_case classic "$HOST/team/multi@$OLD_DIGEST" "" "$ARM64_CONFIG") == "UP_TO_DATE|config" ]]
check "comparison: classic store, unchanged config digest" $?
[[ $(compare_case classic "$HOST/team/multi@$OLD_DIGEST" "" "$OLD_DIGEST") == "UPDATE_AVAILABLE|config" ]]
check "comparison: classic store, changed config digest" $?

# 10. the manual probe works and never prints secrets
set_docker_config "{\"auths\":{\"$HOST\":{\"auth\":\"$GOOD_B64\"}}}"
out=$(HOME=$TMP/home TMPDIR=$TMP/work CURL_CA_BUNDLE=$TMP/cert.pem DOCKER_IMAGE_CHECK_RETRY_BASE=0 \
      bash "$HERE/registry_probe.sh" "$HOST/team/app:v1" 2>&1)
[[ $out == *"Result:     OK (HTTP 200)"* && $out == *"Digest:     $DIGEST"* && $out == *"Credentials: found"* && $out == *"Bearer token: obtained"* ]]
check "registry_probe.sh reports a successful lookup" $? "$out"
[[ $out != *GOODTOKEN* && $out != *ANONTOKEN* && $out != *"$GOOD_B64"* && $out != *testpass* ]]
check "registry_probe.sh never prints tokens or credentials" $? "$out"
out=$(HOME=$TMP/home TMPDIR=$TMP/work CURL_CA_BUNDLE=$TMP/cert.pem DOCKER_IMAGE_CHECK_RETRY_BASE=0 \
      bash "$HERE/registry_probe.sh" "$HOST/team/moved:v1" 2>&1)
[[ $out == *"Result:     OK (HTTP 200)"* && $out == *"redirected to 127.0.0.1:$PORT"* ]]
check "registry_probe.sh reports redirects" $? "$out"
out=$(HOME=$TMP/home TMPDIR=$TMP/work CURL_CA_BUNDLE=$TMP/cert.pem bash "$HERE/registry_probe.sh" "$HOST/team/missing:v1" 2>&1); rc=$?
[[ $rc -eq 1 && $out == *"FAILED: registry returned HTTP 404"* ]]
check "registry_probe.sh reports failures with exit status 1" $? "rc=$rc $out"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
  printf 'Failed checks:\n'
  printf '  - %s\n' "${FAILED_NAMES[@]}"
fi
(( FAIL == 0 ))
