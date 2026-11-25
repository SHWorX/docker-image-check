#!/usr/bin/env bash
#
# Integration test of Telegram delivery (Stage 9) against REAL curl.
#
# The unit tests use a mock curl. This script starts a throwaway HTTPS server on
# 127.0.0.1 that behaves like the Telegram Bot API (self-signed certificate,
# Python standard library only) and drives the checker's real Telegram code
# against it with the real curl. The checker only accepts a loopback address
# as an alternative API host, and only for tests (DOCKER_IMAGE_CHECK_TELEGRAM_API).
# Nothing leaves the machine. Needs: bash, curl (7.58 or newer), openssl,
# python3. If the real jq is missing, the Python stand-in is used.
#
# Usage: tests/integration_telegram.sh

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

openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -days 1 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null ||
  { echo "integration test: cannot create a certificate" >&2; exit 2; }

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
SERVER_LOG=$TMP/server.log
: >"$SERVER_LOG"

# --- throwaway Bot API ---------------------------------------------------------------------

cat >"$TMP/server.py" <<'ENDOFSERVER'
import json, ssl, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, logfile, cert, key = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
TOKEN = "123456:ABCdef_secretTOKEN-xyz"
lock = threading.Lock()
state = {"429": 0, "id": 0}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def answer(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8")
        form = urllib.parse.parse_qs(raw, keep_blank_values=True)
        chat = form.get("chat_id", [""])[0]
        text = form.get("text", [""])[0]
        path = self.path
        with lock:
            state["id"] += 1
            mid = state["id"]
            rec = {"event": "req", "path_ok": path == "/bot%s/sendMessage" % TOKEN, "chat_id": chat,
                   "chars": len(text), "text": text, "preview_off": form.get("disable_web_page_preview", [""])[0],
                   "content_type": self.headers.get("Content-Type", "")}
        if path != "/bot%s/sendMessage" % TOKEN:
            rec["status"] = 401
            self.log(rec)
            return self.answer(401, {"ok": False, "error_code": 401, "description": "Unauthorized"})
        if len(text) > 4096:
            rec["status"] = 400
            self.log(rec)
            return self.answer(400, {"ok": False, "error_code": 400, "description": "Bad Request: message is too long"})
        if chat == "-1":
            rec["status"] = 400
            self.log(rec)
            return self.answer(400, {"ok": False, "error_code": 400, "description": "Bad Request: chat not found"})
        if chat == "-503":
            rec["status"] = 503
            self.log(rec)
            return self.answer(503, {"ok": False, "error_code": 503, "description": "Service Unavailable"})
        if chat == "-429":
            with lock:
                state["429"] += 1
                first = state["429"] == 1
            if first:
                rec["status"] = 429
                self.log(rec)
                return self.answer(429, {"ok": False, "error_code": 429,
                                         "description": "Too Many Requests: retry after 0",
                                         "parameters": {"retry_after": 0}})
        if chat == "-999":
            time.sleep(3)
        rec["status"] = 200
        self.log(rec)
        self.answer(200, {"ok": True, "result": {"message_id": mid}})

    def log(self, rec):
        with lock, open(logfile, "a") as f:
            f.write(json.dumps(rec) + "\n")


srv = ThreadingHTTPServer(("127.0.0.1", port), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("ready", flush=True)
srv.serve_forever()
ENDOFSERVER

python3 "$TMP/server.py" "$PORT" "$SERVER_LOG" "$TMP/cert.pem" "$TMP/key.pem" >"$TMP/server.out" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do grep -q ready "$TMP/server.out" 2>/dev/null && break; sleep 0.1; done
grep -q ready "$TMP/server.out" || { echo "integration test: server did not start"; cat "$TMP/server.out"; exit 2; }

# --- harness ---------------------------------------------------------------------------------

PASS=0
FAIL=0
FAILED_NAMES=()
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAILED_NAMES+=("$1"); FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n     server log tail:\n' "$1" "$2"; tail -n 3 "$SERVER_LOG" | cut -c1-200 | sed 's/^/       /'; }
check() { if (( $2 == 0 )); then ok "$1"; else bad "$1" "${3:-}"; fi; }

# srv_count CHAT [STATUS]: how many requests the server saw for a chat
srv_count() {
  python3 - "$SERVER_LOG" "$1" "${2:-}" <<'ENDOFQ'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
n = [r for r in recs if r["chat_id"] == sys.argv[2] and (not sys.argv[3] or r["status"] == int(sys.argv[3]))]
print(len(n))
ENDOFQ
}

TOKEN='123456:ABCdef_secretTOKEN-xyz'
CHAT=-100123456
SUBJECT='[docker-image-check] testhost: 3 updates available'

# deliver REPORT_FILE: run the checker's Telegram code; print RESULT:ok|parts or RESULT:err|text
deliver() {
  local report=$1
  (
    export HOME=$TMP/home LC_ALL=C TMPDIR=$TMP/work DOCKER_IMAGE_CHECK_RETRY_BASE=0
    export DOCKER_IMAGE_CHECK_TELEGRAM_API=${API:-https://localhost:$PORT}
    if [[ ${NO_CA:-} != 1 ]]; then export CURL_CA_BUNDLE=$TMP/cert.pem; fi
    # shellcheck disable=SC1090
    source "$SCRIPT"
    TELEGRAM_BOT_TOKEN=${TOKEN_USED:-$TOKEN} TELEGRAM_CHAT_ID=$CHAT TELEGRAM_TIMEOUT=10
    REPORT_FILE=$report REPORT_SUBJECT=$SUBJECT
    create_workdir
    if send_telegram_report; then echo "RESULT:ok|$TG_PARTS"; else echo "RESULT:err|$LAST_ERROR"; fi
    n=$(ls "$WORKDIR" | grep -c '\.cfg' || true)
    echo "CFGFILES:$n"
  ) 2>&1
}
result() { grep -o 'RESULT:.*' <<<"$1" | head -1 | sed 's/^RESULT://'; }

mk_report() {
  local file=$1 n=$2 i
  {
    printf 'Docker Image Update Report\n==========================\n\nDate: 2026-11-24 10:00:00\nHost: testhost\n\n'
    printf 'UPDATE_AVAILABLE\n----------------\n\n'
    for (( i = 1; i <= n; i++ )); do
      printf 'Container: ENTRY-%d-START\n  Project: project-%d\n  Image: example.org/team/application-%d:latest\n' "$i" "$i" "$i"
      printf '  Local digest:  sha256:%064d\n  Remote digest: sha256:%064d\n  Note: ENTRY-%d-END\n\n' "$i" "$((i + 1000))" "$i"
    done
    printf 'Summary\n=======\n\nUpdates available: %d\n' "$n"
  } >"$file"
}

echo "real curl: $(curl --version | head -1 | cut -d' ' -f1-2); fake Bot API on https://localhost:$PORT"

# 1. one message: text, chat and encoding arrive exactly as written
REPORT=$TMP/report.txt
printf 'Docker Image Update Report\n==========================\n\nProject: caf\xc3\xa9 \xe2\x82\xac & + %% # = ; " '"'"' \\ /\nSummary: 100%% done\n' >"$REPORT"
out=$(deliver "$REPORT")
[[ $(result "$out") == "ok|1" ]]; check "a short report is delivered in one message" $? "$out"
python3 - "$SERVER_LOG" "$REPORT" "$SUBJECT" "$CHAT" <<'ENDOFCHK'
import json, sys
rec = [json.loads(l) for l in open(sys.argv[1]) if l.strip()][-1]
report = open(sys.argv[2], encoding="utf-8").read()
expected = sys.argv[3] + "\n\n" + report
assert rec["chat_id"] == sys.argv[4], rec["chat_id"]
assert rec["text"].rstrip() == expected.rstrip(), (rec["text"], expected)
assert rec["preview_off"] == "true"
assert rec["status"] == 200 and rec["path_ok"]
ENDOFCHK
check "chat id, text, newlines, UTF-8 and special characters arrive intact" $?
[[ $(grep -o 'CFGFILES:[0-9]*' <<<"$out") == "CFGFILES:0" ]]; check "no curl configuration file is left behind" $?
[[ $out != *"$TOKEN"* && $out != *ABCdef_secretTOKEN* ]]; check "the bot token appears nowhere in the output" $?

# 2. a long report is split into ordered messages below the limit
mk_report "$REPORT" 60
before=$(srv_count "$CHAT")
out=$(deliver "$REPORT")
parts=$(result "$out")
[[ $parts == ok\|[3-9]* || $parts == ok\|[1-9][0-9] ]]; check "a long report is split into several messages" $? "$out"
n=${parts#ok|}
python3 - "$SERVER_LOG" "$before" "$n" <<'ENDOFCHK'
import json, re, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
mine = recs[int(sys.argv[2]):]
n = int(sys.argv[3])
assert len(mine) == n, (len(mine), n)
assert all(r["status"] == 200 for r in mine)
assert all(r["chars"] <= 4096 for r in mine), [r["chars"] for r in mine]
for i, r in enumerate(mine, 1):
    first = r["text"].split("\n", 1)[0]
    assert first == "[%d/%d]" % (i, n), first
seen = re.findall(r"ENTRY-(\d+)-START", "\n".join(r["text"] for r in mine))
ends = re.findall(r"ENTRY-(\d+)-END", "\n".join(r["text"] for r in mine))
assert seen == [str(i) for i in range(1, 61)], seen
assert ends == seen
for r in mine:      # an entry is never split between two messages
    assert r["text"].count("-START") == r["text"].count("-END")
ENDOFCHK
check "every message is at most 4096 characters, in order, with part markers, entries intact" $?

# 3. errors: a client error is not retried, the token stays secret
CHAT=-1
before=$(srv_count -1)
out=$(deliver "$REPORT")
[[ $(result "$out") == "err|Telegram rejected the message (HTTP 400: Bad Request: chat not found)"* ]]; check "an unknown chat is reported with Telegram's reason" $? "$out"
[[ $(( $(srv_count -1) - before )) -eq 1 ]]; check "...and is tried once only" $?

TOKEN_USED='999999:WRONGtokenWRONG'
CHAT=-100123456
out=$(TOKEN_USED=$TOKEN_USED deliver "$REPORT")
[[ $(result "$out") == "err|Telegram rejected the message (HTTP 401: Unauthorized)"* && $out != *WRONGtoken* ]]; check "a wrong token is rejected (HTTP 401), without echoing the token" $? "$out"
TOKEN_USED=""

# 4. retries
CHAT=-429
printf 'Short report\n' >"$REPORT"
before=$(srv_count -429)
out=$(deliver "$REPORT")
[[ $(result "$out") == "ok|1" && $(( $(srv_count -429) - before )) -eq 2 ]]; check "HTTP 429 with retry_after is retried once and then succeeds" $? "$out"
CHAT=-503
before=$(srv_count -503)
out=$(deliver "$REPORT")
[[ $(result "$out") == err*"gave up after 3 attempt(s)" && $(( $(srv_count -503) - before )) -eq 3 ]]; check "a persistent HTTP 503 is tried three times, then reported" $? "$out"
CHAT=-100123456

# 5. TLS verification
before=$(srv_count "$CHAT")
out=$(NO_CA=1 deliver "$REPORT")
[[ $(result "$out") == err*"curl exit status 60"* && $(srv_count "$CHAT") == "$before" ]]; check "an untrusted certificate is rejected (exit status 60); nothing is sent" $? "$out"
if grep -n -i 'insecure' "$SCRIPT" | grep -q .; then r=1; else r=0; fi
check "the script never writes an 'insecure' option" $r

# 6. the token goes only to Telegram (or a loopback address in tests)
before=$(wc -l <"$SERVER_LOG")
out=$(API=https://evil.example.net deliver "$REPORT")
[[ $(result "$out") == "err|refusing to send the Telegram token to https://evil.example.net"* && $(wc -l <"$SERVER_LOG") == "$before" ]]; check "a non-Telegram, non-loopback API host is refused" $? "$out"

# 7. nothing sensitive in the process list while a message is in flight
CHAT=-999
( deliver "$REPORT" >"$TMP/slow.out" ) &
slow_pid=$!
seen=0; leak=""
while kill -0 "$slow_pid" 2>/dev/null; do
  while IFS= read -r line; do
    [[ $line == *"curl -q -K"* ]] || continue
    seen=$((seen + 1))
    [[ $line =~ ^curl\ -q\ -K\ /[^\ ]+$ ]] || leak="unexpected argument list: $line"
    for needle in 123456 ABCdef secretTOKEN -999 localhost 127.0.0.1 "$PORT" sendMessage "/bot" api.telegram; do
      [[ $line != *"$needle"* ]] || leak="$needle in: $line"
    done
  done < <(ps -eo args 2>/dev/null)
  sleep 0.05
done
wait "$slow_pid"
CHAT=-100123456
[[ $seen -gt 0 ]]; check "a curl process was observed while the message was being sent" $? "no curl process seen"
[[ -z $leak ]]; check "process list shows only 'curl -q -K <file>': no token, chat id, host or URL" $? "$leak"
[[ $(result "$(<"$TMP/slow.out")") == "ok|1" ]]; check "the slow delivery still succeeded" $? "$(<"$TMP/slow.out")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
  printf 'Failed checks:\n'
  printf '  - %s\n' "${FAILED_NAMES[@]}"
fi
(( FAIL == 0 ))
